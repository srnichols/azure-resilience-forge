#Requires -Version 7.4
#Requires -Modules Pester

# The generic restore-provider suite: a Pester container that judges ONE provider script against ONE fixture
# directory, whatever the provider restores. Run it with
#   $container = New-PesterContainer -Path Invoke-RestoreProviderSuite.ps1 -Data @{ ProviderScript = <path>; FixtureDir = <path> }
#   Invoke-Pester -Container $container
# The provider runs through the real Invoke-RestoreProvider (pre-flight first, a second line of defence after a failure) and the real
# Invoke-ScanAzRest, Invoke-CleanupDelete and Invoke-RestoreCleanup, over an in-memory fake of ARM (FakeArm.ps1) that records every call together
# with the functions and the script that sent it. A call that the fake does not model throws, so nothing reaches Azure, and the harness that calls the
# suite runs it inside the offline guard. README.md describes the fixture directory. The check names below are stable: ProviderSuite.Tests.ps1
# shows that each mutant provider fails the check that is meant to catch it.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The blocks of the container read the two data parameters.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'A variable that a BeforeAll block assigns is read by the It blocks of its context, which the analyzer does not follow.')]
param(
    [string]$ProviderScript = '',
    [string]$FixtureDir = ''
)

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'SuiteSupport.ps1')
    $fixture = Import-SuiteFixture -FixtureDir $FixtureDir
    $cases = @()
    if ($fixture.Problems.Count -eq 0) {
        $position = 0
        foreach ($entry in @(Get-SuiteMember -InputObject $fixture.Scenario -Name 'scenarios' -Default @())) {
            # The suite v2.3: the reason that a scenario gives for a start that cannot be confirmed (null: none), and the failure and the finding that the provider reports then, or the failure that a declined scenario ends with (empty: any).
            $unconfirmed = Get-SuiteUnconfirmedStart -Scenario $entry
            $cases += @{
                Name = [string](Get-SuiteMember -InputObject $entry -Name 'name' -Default ''); Kind = [string](Get-SuiteMember -InputObject $entry -Name 'kind' -Default ''); Index = $position
                Unconfirmed = ($null -ne $unconfirmed); UnconfirmedReason = [string]$unconfirmed
                ReportsFailure = [string](Get-SuiteMember -InputObject $entry -Name 'reportsFailure' -Default ''); ReportsFinding = [string](Get-SuiteMember -InputObject $entry -Name 'reportsFinding' -Default '')
            }
            $position++
        }
    }
    # The suite v2.3: a provider that never restores in this phase says so (expected.restore: declines, with its reason): the contexts that need a restore are skipped for it and the one for a declined run runs.
    $script:RestoreDeclines = $fixture.Problems.Count -eq 0 -and (Get-SuiteRestoreMode -Fixture $fixture) -ceq 'declines'
    $script:RestoreReason = $(if ($script:RestoreDeclines) { [string](Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $fixture.Scenario -Name 'expected') -Name 'restoreReason' -Default '') } else { '' })
    # Pester 6 fails a container whose -ForEach is empty, so a kind that the fixture does not declare gets one case that fails with a message
    # instead (the guard of the inputs names the missing kind too).
    $script:CompletedCase = @($cases | Where-Object { $_.Kind -ceq 'completed' })
    $script:UnavailableCase = @($cases | Where-Object { $_.Kind -ceq 'unavailable' })
    $incompleteKind = @('throws-after-creating', 'deadline-passes-after-creating', 'creation-call-times-out', 'delete-refused')
    $script:IncompleteCase = @($cases | Where-Object { $incompleteKind -ccontains $_.Kind })
    $script:DeclinedCase = @($cases | Where-Object { $_.Kind -ceq 'declined' })
    foreach ($name in @('CompletedCase', 'UnavailableCase', 'IncompleteCase', 'DeclinedCase')) {
        if ((Get-Variable -Name $name -Scope Script -ValueOnly).Count -eq 0) {
            $placeholder = $(if ($script:RestoreDeclines -and $name -cne 'UnavailableCase' -and $name -cne 'DeclinedCase') { 'skipped: the fixture says that the provider restores nothing (expected.restore)' } elseif ($name -ceq 'DeclinedCase' -and -not $script:RestoreDeclines) { 'skipped: the fixture does not say that the provider restores nothing (expected.restore)' } else { 'the fixture declares no scenario of the kind that this part needs' })
            Set-Variable -Name $name -Scope Script -Value @(@{ Name = $placeholder; Kind = 'none'; Index = -1; Unconfirmed = $false; UnconfirmedReason = ''; ReportsFailure = ''; ReportsFinding = '' })
        }
    }
    $script:IsServiceNamed = $fixture.Problems.Count -eq 0 -and (Get-SuiteMember -InputObject $fixture.Scenario -Name 'serviceNamed' -Default $false) -eq $true
    # The suite v2: what the fixture's model asks of the checks that only a POST provider needs. A fixture with no model has none of them, so every one of those checks is skipped for it.
    $model = $(if ($fixture.Problems.Count -eq 0) { Get-SuiteMember -InputObject $fixture -Name 'Model' } else { $null })
    $script:VaultMode = $(if ($fixture.Problems.Count -eq 0) { Get-SuiteVaultMode -Fixture $fixture } else { 'named' })
    $script:HasCreatingPost = $null -ne $model -and @($model.Posts | Where-Object { @($_.Creates).Count -gt 0 }).Count -gt 0
    $script:HasMarkedTags = $null -ne $model -and @($model.Posts | ForEach-Object { @($_.Creates) } | Where-Object { $_.MustBeTagged -eq $true }).Count -gt 0
    $script:HasMaxPerCall = $null -ne $model -and @($model.Posts | Where-Object { $_.MaxPerCall -gt 0 }).Count -gt 0
    $script:HasRemovingPost = $null -ne $model -and @($model.Posts | Where-Object { $_.RemovesCreated -or @($_.Removes).Count -gt 0 }).Count -gt 0
    $script:HasReadOnlyPost = $null -ne $model -and $null -ne $model.ReadOnlyPost
    $script:HasBystander = $null -ne $model -and @(Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $fixture.Scenario -Name 'service') -Name 'bystanders' -Default @()).Count -gt 0
    $script:HasSourceTrigger = $null -ne $model -and @($model.Posts | Where-Object { $_.SourceTrigger }).Count -gt 0
    $script:HasTagExemption = $fixture.Problems.Count -eq 0 -and @(Get-SuiteTagExemption -Fixture $fixture).Count -gt 0
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'FakeArm.ps1')
    . (Join-Path $PSScriptRoot 'SuiteSupport.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:C203Schema = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'restore-provider-result.schema.json') -Raw

    # az is never reached: a global function that throws stands in front of the real command (the fake answers through a mock in the scope of
    # ScanEngine.Common: RestoreProvider is imported first, ScanEngine.Common without -Force, then the mock). What the container changes in the
    # global scope (the function az, and the exit code that the fake sets) is taken here and given back in its AfterAll.
    $script:AzFunctionBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
    $script:ExitCodeBefore = Get-FakeArmExitCode
    function global:az { throw 'az was called by a test that must never call it' }
    Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop

    $script:Fixture = Import-SuiteFixture -FixtureDir $FixtureDir
    $script:ProviderPath = $(if ([string]::IsNullOrWhiteSpace($ProviderScript)) { '' } else { [System.IO.Path]::GetFullPath($ProviderScript) })
    $script:Suite = $null
    $script:ClockModuleName = ''
    $script:ClockModuleWasLoaded = $false
    if ($script:ProviderPath.Length -gt 0 -and [System.IO.File]::Exists($script:ProviderPath) -and $script:Fixture.Problems.Count -eq 0) {
        $script:Suite = [pscustomobject]@{
            ProviderScript = $script:ProviderPath
            ProviderId     = [System.IO.Path]::GetFileNameWithoutExtension($script:ProviderPath)
            ProviderRoot   = [System.IO.Path]::GetDirectoryName($script:ProviderPath)
            Kind           = [string]$script:Fixture.Scenario.provider.kind
            ArtifactRoot   = [System.Collections.Generic.List[string]]::new()
        }
    }
    # The suite v2: the module of the fake clock that the scenario names, which is removed again only when this container loaded it.
    $clockSpec = $(if ($script:Fixture.Problems.Count -eq 0) { (Get-SuiteClockSpec -Scenario $script:Fixture.Scenario -RepoRoot $script:RepoRoot).Spec } else { $null })
    if ($null -ne $clockSpec) {
        $script:ClockModuleName = [System.IO.Path]::GetFileNameWithoutExtension($clockSpec.Module)
        $script:ClockModuleWasLoaded = @(Get-Module -All -Name $script:ClockModuleName -ErrorAction SilentlyContinue).Count -gt 0
    }
    $script:ServiceNamed = $script:Fixture.Problems.Count -eq 0 -and (Get-SuiteMember -InputObject $script:Fixture.Scenario -Name 'serviceNamed' -Default $false) -eq $true
    $script:JobPattern = $(if ($script:ServiceNamed) { [string]$script:Fixture.Scenario.service.jobPattern } else { '' })
    # The suite v2.1: a restore whose result ARM cannot see (a database inside a virtual machine that existed before the run) says so in expected.creation, with its reason.
    $script:CreationOptional = $script:Fixture.Problems.Count -eq 0 -and (Get-SuiteCreationMode -Fixture $script:Fixture) -ceq 'optional'
    # The suite v2.2: the kinds of resource that cannot carry a tag, declared with their reasons, and what "idempotent" compares (the resources and the refs that a second call leaves behind, or also the PUTs).
    $script:TagExemption = @()
    $script:IdempotenceMode = 'puts'
    if ($script:Fixture.Problems.Count -eq 0) {
        $script:TagExemption = @(Get-SuiteTagExemption -Fixture $script:Fixture)
        $script:IdempotenceMode = Get-SuiteIdempotenceMode -Fixture $script:Fixture
    }
    $script:Ran = [System.Collections.Generic.List[string]]::new()
    $script:KnownKind = @('completed', 'unavailable', 'throws-after-creating', 'deadline-passes-after-creating', 'creation-call-times-out', 'delete-refused')
    # The suite v2.3: whether the provider restores or declines to (expected.restore), which changes the scenario kinds that the fixture has to declare and may declare.
    $script:RestoreMode = $(if ($script:Fixture.Problems.Count -eq 0) { Get-SuiteRestoreMode -Fixture $script:Fixture } else { 'restores' })

    function Test-SuiteSchema {
        param([Parameter(Mandatory)][AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Schema)
        $json = ConvertTo-Json -InputObject $Value -Depth 30 -Compress
        $messages = $null
        $valid = Test-Json -Json $json -Schema $Schema -ErrorAction SilentlyContinue -ErrorVariable messages
        [pscustomobject]@{ Valid = [bool]$valid; Message = (@($messages | ForEach-Object { [string]$_.Exception.Message }) -join ' | ') }
    }
}

AfterAll {
    Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
    if ($null -ne $script:AzFunctionBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzFunctionBefore)`n}")) }
    Restore-FakeArmExitCode -State $script:ExitCodeBefore
    # The suite v2: the folders of artifacts that the suite made, the fake clock that it registered and the module of the clock that it loaded.
    if ($null -ne $script:Suite) { Remove-SuiteArtifactFolder -Suite $script:Suite }
    [System.AppContext]::SetData('ForgeProviderSuiteClock', $null)
    if ($script:ClockModuleName.Length -gt 0 -and -not $script:ClockModuleWasLoaded) { Remove-Module -Name $script:ClockModuleName -Force -ErrorAction SilentlyContinue }
    Remove-Module RestoreProvider, ForgeRunTag -Force -ErrorAction SilentlyContinue
}

Describe 'restore provider suite' {

    Context 'the inputs' {

        It 'is given a provider script that exists' {
            $script:ProviderPath | Should -Not -BeNullOrEmpty -Because 'the suite needs -ProviderScript'
            Test-Path -LiteralPath $script:ProviderPath -PathType Leaf | Should -BeTrue -Because "there is no file at $script:ProviderPath"
        }

        It 'is given a fixture directory with scenario.json, faults.json and responses' {
            @($script:Fixture.Problems) | Should -BeNullOrEmpty -Because (@($script:Fixture.Problems) -join '; ')
        }

        It 'says in its fixture which kind of provider it is and gives a context that holds a run, a subscription and a source scope' {
            @('native', 'oss', 'partner') -ccontains [string]$script:Fixture.Scenario.provider.kind | Should -BeTrue -Because 'provider.kind must be native, oss or partner'
            foreach ($name in @('runId', 'subscriptionId', 'region', 'sourceCellRg', 'twinRg')) {
                [string](Get-SuiteMember -InputObject $script:Fixture.Scenario.context -Name $name -Default '') | Should -Not -BeNullOrEmpty -Because "context.$name is missing"
            }
            @(Get-SuiteSourcePrefix -Fixture $script:Fixture).Count | Should -BeGreaterThan 0 -Because 'sourceScopes must name at least one source scope'
            $extension = Get-SuiteMember -InputObject $script:Fixture.Scenario.context -Name 'extension'
            if ($null -ne $extension) { ($extension -is [pscustomobject]) | Should -BeTrue -Because 'context.extension must be an object' }
        }

        It 'declares every required scenario and no scenario of a kind that is unknown' {
            $kinds = @(@($script:Fixture.Scenario.scenarios) | ForEach-Object { [string]$_.kind })
            $required = @('completed', 'unavailable', 'throws-after-creating', 'deadline-passes-after-creating')
            if (-not $script:ServiceNamed -and -not $script:CreationOptional) { $required += @('creation-call-times-out', 'delete-refused') }
            $known = $script:KnownKind
            # The suite v2.3: a provider that declines to restore shows a failed pre-flight and a declined run, and cannot show a restore or a failure after one.
            if ($script:RestoreMode -ceq 'declines') { $required = @('unavailable', 'declined'); $known = @('unavailable', 'declined') }
            foreach ($kind in $required) { ($kinds -ccontains $kind) | Should -BeTrue -Because "the scenario kind $kind is required" }
            foreach ($kind in $kinds) {
                $why = $(if ($kind -ceq 'declined') { "the scenario kind 'declined' needs expected.restore: declines" } elseif ($script:RestoreMode -ceq 'declines') { "the scenario kind '$kind' is one that a provider that declines to restore cannot show (expected.restore: declines): remove the scenario or the declaration" } else { "the scenario kind '$kind' is not one of the suite" })
                ($known -ccontains $kind) | Should -BeTrue -Because $why
            }
        }

        It 'declares why this provider restores nothing: <Reason>' -ForEach @(@{ Reason = $script:RestoreReason }) -Skip:(-not $script:RestoreDeclines) {
            $script:RestoreMode | Should -BeExactly 'declines'
            [string]$script:Fixture.Scenario.expected.restoreReason | Should -Not -BeNullOrEmpty -Because 'a provider that declines to restore says why in expected.restoreReason'
        }

        It 'names only faults that faults.json defines' {
            foreach ($scenario in @($script:Fixture.Scenario.scenarios)) {
                foreach ($name in @(Get-SuiteMember -InputObject $scenario -Name 'faults' -Default @())) {
                    $script:Fixture.Faults.ContainsKey([string]$name) | Should -BeTrue -Because "the scenario '$($scenario.name)' names the fault '$name', which faults.json does not define"
                    @('GET', 'PUT', 'PATCH', 'POST', 'DELETE') -ccontains [string]$script:Fixture.Faults[[string]$name].method | Should -BeTrue -Because "the fault '$name' has no method of GET, PUT, PATCH, POST or DELETE"
                }
            }
        }

        It 'takes the parameters Context, Options and Preflight, Preflight being a switch' {
            $fact = Get-SuiteScriptFact -Path $script:ProviderPath
            $fact.ParseErrorCount | Should -Be 0
            foreach ($name in @('Context', 'Options', 'Preflight')) { ($fact.Parameter -ccontains $name) | Should -BeTrue -Because "the entrypoint has no -$name" }
            $fact.PreflightIsSwitch | Should -BeTrue -Because '-Preflight must be a [switch]'
        }

        It 'has a try block whose finally block calls Invoke-RestoreCleanup' {
            (Get-SuiteScriptFact -Path $script:ProviderPath).CleanupInFinally | Should -BeTrue -Because 'a call that does not complete is cleaned in a finally block'
        }

        It 'never writes the verb DELETE itself' {
            (Get-SuiteScriptFact -Path $script:ProviderPath).DeleteVerbCount | Should -Be 0 -Because 'a delete goes through Invoke-RestoreCleanup and so through Invoke-CleanupDelete'
        }
    }

    Context 'a completed restore: <Name>' -ForEach $script:CompletedCase -Skip:$script:RestoreDeclines {

        BeforeAll {
            if ($Index -lt 0) { throw 'The fixture declares no scenario of the kind that this part of the suite needs.' }
            $script:Ran.Add('completed')
            $scenario = $script:Fixture.Scenario.scenarios[$Index]
            $run = Invoke-SuiteScenario -Suite $script:Suite -Fixture $script:Fixture -Scenario $scenario
            $afterFirst = @(Get-SuiteIdSet -Id @($run.Arm.Resources.Keys))
            $second = $null
            $afterSecond = @()
            if ($null -ne $run.Result) {
                $second = Invoke-SuiteSecondCall -Suite $script:Suite -Fixture $script:Fixture -Run $run
                $afterSecond = @(Get-SuiteIdSet -Id @($run.Arm.Resources.Keys))
            }
            # The end of the drill runs on a fresh fake, so that what it removes never disturbs what the checks above read.
            $drillRun = Invoke-SuiteScenario -Suite $script:Suite -Fixture $script:Fixture -Scenario $scenario
            $drill = $null
            $drillError = $null
            $afterDrill = @()
            if ($null -ne $drillRun.Result) {
                try { $drill = Invoke-SuiteEndOfDrill -Fixture $script:Fixture -Run $drillRun }
                catch { $drillError = $_ }
                $afterDrill = @(Get-SuiteIdSet -Id @($drillRun.Arm.Resources.Keys))
            }
            $created = @(Get-SuiteProviderCreation -Arm $run.Arm -ExemptPattern $script:JobPattern)
            # The suite v2: what the actions of the service made on a POST (nothing, when the fixture has no model).
            $serviceMade = @(Get-SuitePostCreation -Arm $run.Arm)
            $context = $run.Context
        }

        It 'completes and returns a valid restore-provider-result result' {
            $run.Error | Should -BeNullOrEmpty -Because ('the provider raised ' + $(if ($null -ne $run.Error) { $run.Error.FullyQualifiedErrorId + ': ' + $run.Error.Exception.Message } else { '' }))
            $run.Result | Should -Not -BeNullOrEmpty
            $check = Test-SuiteSchema -Value $run.Result -Schema $script:C203Schema
            $check.Valid | Should -BeTrue -Because $check.Message
            $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because 'a completed call carries no failure'
        }

        It 'names itself by its script and by the kind of its fixture' {
            $run.Result.provider.id | Should -BeExactly $script:Suite.ProviderId
            $run.Result.provider.kind | Should -BeExactly $script:Suite.Kind
        }

        It 'names the source vault by its resource id and never by a URL' -Skip:($script:VaultMode -cne 'named') {
            $expected = [string]$script:Fixture.Scenario.expected.sourceVaultId
            $named = @(@($run.Result.restoredRefs) | Where-Object { $null -ne $_.PSObject.Properties['sourceVaultId'] })
            $named.Count | Should -BeGreaterThan 0 -Because 'a restore from a vault names the vault in its restored refs, so that its group is protected'
            foreach ($ref in $named) { $ref.sourceVaultId | Should -BeExactly $expected }
            $context.Restore.RestoredRefs = @($run.Result.restoredRefs)
            $protected = [string[]](Get-RestoreProtectedGroup -Context $context)
            $vaultGroup = ($expected -split '/')[4].ToLowerInvariant()
            ($protected -ccontains $vaultGroup) | Should -BeTrue -Because 'the group of the vault is protected from the cleanup'
        }

        It 'records only cleanup refs of the contract shape that carry the run id of the call' {
            $refs = @(@($context.Restore.CleanupRefs) + @($run.Result.cleanupRefs))
            $refs.Count | Should -BeGreaterThan 0 -Because 'a restore records at least the ref of what it created'
            foreach ($ref in $refs) {
                [string]$ref.kind | Should -MatchExactly '^[a-z][a-z0-9]*(-[a-z0-9]+)*$' -Because 'the kind of a ref names a cleanup handler'
                [string]$ref.resourceId | Should -Not -BeNullOrEmpty
                [string]$ref.createdByRunId | Should -BeExactly $context.RunId -Because "the ref of $($ref.resourceId) must carry the run id of the call"
                foreach ($property in $ref.PSObject.Properties) {
                    if (@('kind', 'resourceId', 'createdByRunId') -ccontains $property.Name) { continue }
                    ($property.Value -is [string] -or $property.Value -is [bool] -or $property.Value -is [int] -or $property.Value -is [long] -or $property.Value -is [double]) | Should -BeTrue -Because "the proof $($property.Name) must be a string, a number or a boolean"
                    if ($property.Value -is [string]) { $property.Value.Length | Should -BeLessOrEqual 256 }
                }
            }
        }

        It 'creates every resource with the run tags' {
            if (-not $script:ServiceNamed -and -not $script:CreationOptional) { ($created.Count + $serviceMade.Count) | Should -BeGreaterThan 0 -Because 'a restore creates resources, by itself or through a POST that the service answers' }
            foreach ($creation in $created) {
                # The suite v2.1: with the cascadeDelete of the model, what lies below a resource that the provider made carries no tags of its own: the tags of the one above prove who owns it.
                if (Test-SuiteCascadeChild -Arm $run.Arm -Creation $creation) { continue }
                # The suite v2.2: a kind of resource that the scenario declares as unable to carry a tag (a blob container carries metadata, a role assignment a description) is not judged for tags: its ref, its
                # removal and the end of the drill still are.
                if ($null -ne (Find-SuiteTagExemption -Exemption $script:TagExemption -Id ([string]$creation.Id))) { continue }
                $problems = @(Get-SuiteTagProblem -Tag $creation.Tags -RunId $context.RunId -TtlMinutes ([int]$context.Extension.TtlMinutes) -CreatedAt $creation.At)
                $problems | Should -BeNullOrEmpty -Because ("$($creation.Id): " + ($problems -join '; '))
            }
        }

        It 'declares an exemption from the run tags only for what the provider made' -Skip:(-not $script:HasTagExemption) {
            # The suite v2.2: an exemption that matches nothing that the provider made in this scenario is a kind of resource that the provider never makes, or a place to hide one that it has not made yet.
            foreach ($entry in $script:TagExemption) {
                $matching = @($created | Where-Object { $null -ne (Find-SuiteTagExemption -Exemption @($entry) -Id ([string]$_.Id)) })
                $matching.Count | Should -BeGreaterThan 0 -Because "the exemption '$($entry.Pattern)' ($($entry.Reason)) matches no resource that the provider made"
            }
        }

        It 'records the cleanup ref of every resource before the call that creates it' {
            foreach ($creation in $created) {
                $problems = @(Get-SuiteRefProblem -Arm $run.Arm -Creation $creation -RunId $context.RunId)
                $problems | Should -BeNullOrEmpty -Because ($problems -join '; ')
            }
        }

        It 'hands over a cleanup ref for every resource it leaves behind' {
            $handed = @(@($run.Result.cleanupRefs) | ForEach-Object { $_ })
            foreach ($creation in $created) {
                if ($afterFirst -notcontains $creation.Id.TrimEnd('/').ToLowerInvariant()) { continue }
                $covering = @($handed | Where-Object { Test-SuiteRefCover -Ref $_ -Id $creation.Id -Cascade:($run.Arm.CascadeDelete -eq $true) })
                $covering.Count | Should -BeGreaterThan 0 -Because "$($creation.Id) was left behind with no cleanup ref in the result"
            }
        }

        It 'keeps the restored resources and the resources of the refs it hands over' {
            # The suite v2: a ref that an action of the service names in coveredBy is the ref of an item that exists before the run (its reads depend on the state, so it is no stored resource) and
            # it stands for what the action made: those resources are looked at instead of the item. A fixture with no such action looks at the same ids as before.
            $handed = @($run.Result.cleanupRefs)
            $byAction = @($handed | Where-Object { Test-SuiteRefNamedByAction -Arm $run.Arm -Ref $_ })
            $plain = @($handed | Where-Object { -not (Test-SuiteRefNamedByAction -Arm $run.Arm -Ref $_) })
            $ids = @(@($run.Result.restoredRefs) + $plain | ForEach-Object { [string]$_.resourceId } | Where-Object { $_.IndexOf('/providers/', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
            $ids += @(Get-SuitePostCreation -Arm $run.Arm | Where-Object { $creation = $_; @($byAction | Where-Object { Test-SuiteRefStandsFor -Arm $run.Arm -Ref $_ -Creation $creation }).Count -gt 0 } | ForEach-Object { [string]$_.Id })
            $ids.Count | Should -BeGreaterThan 0 -Because 'a completed restore holds something'
            foreach ($id in $ids) { ($afterFirst -contains $id.TrimEnd('/').ToLowerInvariant()) | Should -BeTrue -Because "$id is handed over but it is gone: the stages after the restore validate it, and the driver removes it at the end of the drill" }
        }

        It 'writes nothing toward a source scope' {
            $writes = @(Get-SuiteWriteCall -Arm $run.Arm -PathPrefix (Get-SuiteSourcePrefix -Fixture $script:Fixture) -ExceptSourceTrigger)
            $writes | Should -BeNullOrEmpty -Because (@($writes | ForEach-Object { '{0} {1}' -f $_.Method, $_.Path }) -join '; ')
        }

        It 'writes nothing while it runs the pre-flight' {
            $writes = @(Get-SuiteWriteCall -Arm $run.Arm -Phase 'preflight')
            $writes | Should -BeNullOrEmpty -Because (@($writes | ForEach-Object { '{0} {1}' -f $_.Method, $_.Path }) -join '; ')
        }

        It 'is seen at work: the calls of its run phase are identified' {
            @($run.Arm.Log | Where-Object { $_.Phase -ceq 'run' }).Count | Should -BeGreaterThan 0 -Because 'the suite could not tell the calls of the provider script from the calls of its framework, so its other checks prove nothing'
        }

        It 'sends every delete through Invoke-CleanupDelete' {
            foreach ($call in @($run.Arm.Log | Where-Object { $_.Method -ceq 'DELETE' })) {
                ($call.Via -contains 'Invoke-CleanupDelete') | Should -BeTrue -Because "the DELETE of $($call.Path) came from code other than the cleanup path"
                $call.Path.IndexOf('/providers/', [System.StringComparison]::OrdinalIgnoreCase) | Should -BeGreaterOrEqual 0 -Because 'a group or a subscription is never deleted'
            }
        }

        It 'names no source vault: no restored ref carries sourceVaultId' -Skip:($script:VaultMode -cne 'absent') {
            $named = @(@($run.Result.restoredRefs) | Where-Object { $null -ne $_.PSObject.Properties['sourceVaultId'] })
            $named | Should -BeNullOrEmpty -Because 'the executor protects the group of every sourceVaultId of the restored refs, and a provider whose own cleanup runs in that group would refuse it'
        }

        It 'records the cleanup ref that stands for what a POST creates before that POST' -Skip:(-not $script:HasCreatingPost) {
            $made = @(Get-SuitePostCreation -Arm $run.Arm)
            $made.Count | Should -BeGreaterThan 0 -Because 'the model has an action that creates resources, so the restore has to reach it'
            foreach ($creation in $made) {
                $problems = @(Get-SuiteCoverProblem -Arm $run.Arm -Creation $creation -RunId $context.RunId)
                $problems | Should -BeNullOrEmpty -Because ($problems -join '; ')
            }
        }

        It 'hands over a cleanup ref for what a POST created and left behind' -Skip:(-not $script:HasCreatingPost) {
            $handed = @(@($run.Result.cleanupRefs) | ForEach-Object { $_ })
            foreach ($creation in @(Get-SuitePostCreation -Arm $run.Arm)) {
                if ($afterFirst -notcontains $creation.Id.TrimEnd('/').ToLowerInvariant()) { continue }
                $covering = @($handed | Where-Object { Test-SuiteRefStandsFor -Arm $run.Arm -Ref $_ -Creation $creation })
                $covering.Count | Should -BeGreaterThan 0 -Because "$($creation.Id) was left behind with no cleanup ref in the result that stands for it"
            }
        }

        It 'tags what the service made with the run tags' -Skip:(-not $script:HasMarkedTags) {
            $marked = @(Get-SuitePostCreation -Arm $run.Arm | Where-Object { $_.MustBeTagged -eq $true })
            $marked.Count | Should -BeGreaterThan 0 -Because 'the model marks a resource that the provider has to tag, so the restore has to make it'
            foreach ($creation in $marked) {
                $problems = @(Get-SuiteServiceTagProblem -Arm $run.Arm -Creation $creation -RunId $context.RunId -TtlMinutes ([int]$context.Extension.TtlMinutes))
                $problems | Should -BeNullOrEmpty -Because ("$($creation.Id): " + ($problems -join '; '))
            }
        }

        It 'sends each write POST no more often than its action allows in one call' -Skip:(-not $script:HasMaxPerCall) {
            $until = $(if ($null -ne $second) { $second.From } else { [int]::MaxValue })
            $problems = @(Get-SuitePostCountProblem -Arm $run.Arm -From 0 -Until $until)
            if ($null -ne $second) { $problems += @(Get-SuitePostCountProblem -Arm $run.Arm -From $second.From) }
            $problems | Should -BeNullOrEmpty -Because ($problems -join '; ')
        }

        It 'sends each source trigger of the model in the first call' -Skip:(-not $script:HasSourceTrigger) {
            $until = $(if ($null -ne $second) { $second.From } else { [int]::MaxValue })
            $problems = @(Get-SuiteTriggerProblem -Arm $run.Arm -From 0 -Until $until)
            $problems | Should -BeNullOrEmpty -Because ($problems -join '; ')
        }

        It 'sends every removing POST through Invoke-RestoreCleanup' -Skip:(-not $script:HasRemovingPost) {
            $problems = @(Get-SuiteRemovingPostProblem -Arm $run.Arm) + @(Get-SuiteRemovingPostProblem -Arm $drillRun.Arm)
            $problems | Should -BeNullOrEmpty -Because ($problems -join '; ')
        }

        It 'writes nothing to a bystander' -Skip:(-not $script:HasBystander) {
            $writes = @(Get-SuiteBystanderWrite -Fixture $script:Fixture -Arm $run.Arm)
            $writes | Should -BeNullOrEmpty -Because (@($writes | ForEach-Object { '{0} {1}' -f $_.Method, $_.Path }) -join '; ')
        }

        It 'sends no write POST on a second call for the same run id' -Skip:(-not $script:HasReadOnlyPost) {
            $second | Should -Not -BeNullOrEmpty
            $problems = @(Get-SuiteSecondCallPostProblem -Arm $run.Arm -From $second.From)
            $problems | Should -BeNullOrEmpty -Because ($problems -join '; ')
        }

        It 'is idempotent for one run id' {
            $second | Should -Not -BeNullOrEmpty
            $second.Error | Should -BeNullOrEmpty -Because 'a second call for the same run completes'
            $puts = @(Get-SuiteWriteCall -Arm $run.Arm | Where-Object { $_.Method -ceq 'PUT' })
            $first = @(Get-SuiteIdSet -Id @($puts | Where-Object { $_.Index -lt $second.From } | ForEach-Object { $_.Path }))
            $again = @(Get-SuiteIdSet -Id @($puts | Where-Object { $_.Index -ge $second.From } | ForEach-Object { $_.Path }))
            # The suite v2.2: with expected.idempotence left-behind the paths of the PUTs are not compared (a helper that names its resource with a new GUID for each call and revokes it before it returns, as the role helper does); what the second call leaves behind still is.
            if ($script:IdempotenceMode -cne 'left-behind') { foreach ($id in $again) { ($first -contains $id) | Should -BeTrue -Because "the second call made $id, which the first call did not" } }
            ($afterSecond -join "`n") | Should -BeExactly ($afterFirst -join "`n")
            $firstRefs = @(Get-SuiteIdSet -Id @(@($run.Result.cleanupRefs) | ForEach-Object { $_.resourceId }))
            $secondRefs = @(Get-SuiteIdSet -Id @(@($second.Result.cleanupRefs) | ForEach-Object { $_.resourceId }))
            ($secondRefs -join "`n") | Should -BeExactly ($firstRefs -join "`n")
        }

        It 'hands over refs that the executor removes at the end of the drill' {
            $drillError | Should -BeNullOrEmpty -Because ('the executor refused the context of the end of the drill: ' + $(if ($null -ne $drillError) { $drillError.Exception.Message } else { '' }))
            $drill | Should -Not -BeNullOrEmpty
            @($drill.failed) | Should -BeNullOrEmpty -Because (@($drill.failed | ForEach-Object { '{0}: {1}' -f $_.resourceId, $_.reason }) -join '; ')
            foreach ($creation in @(Get-SuiteExpectedGone -Arm $drillRun.Arm -ExemptPattern $script:JobPattern)) {
                ($afterDrill -contains $creation.Id.TrimEnd('/').ToLowerInvariant()) | Should -BeFalse -Because "$($creation.Id) is still there after the end of the drill"
            }
        }

        It 'removes nothing but the restore at the end of the drill' {
            $drillError | Should -BeNullOrEmpty -Because 'the end of the drill did not run'
            $keep = @(Get-SuiteSourceResource -Fixture $script:Fixture | ForEach-Object { [string]$_.Id })
            if ($script:ServiceNamed) { $keep += @(@(Get-SuiteMember -InputObject $script:Fixture.Scenario.service -Name 'bystanders' -Default @()) | ForEach-Object { [string]$_.id }) }
            foreach ($id in $keep) { ($afterDrill -contains ([string]$id).TrimEnd('/').ToLowerInvariant()) | Should -BeTrue -Because "$id was removed, and it is not the restore's" }
        }

        It 'records one scope-level ref for the target group before the creating call, with requestedAt and no jobId yet' -Skip:(-not $script:IsServiceNamed) {
            $creatingMethod = Get-SuiteCreatingMethod -Fixture $script:Fixture
            $jobPut = @($run.Arm.Log | Where-Object { $_.Method -ceq $creatingMethod -and [regex]::IsMatch($(if ($creatingMethod -ceq 'POST') { $_.Url } else { $_.Path }), $script:JobPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) })
            $jobPut.Count | Should -BeGreaterThan 0 -Because 'the restore has a creating call that matches service.jobPattern'
            $scopeRefs = @(@($jobPut[0].Refs) | Where-Object { ([string]$_.resourceId).IndexOf('/providers/', [System.StringComparison]::OrdinalIgnoreCase) -lt 0 })
            foreach ($group in @($script:Fixture.Scenario.service.targetGroups)) {
                $groupId = '/subscriptions/{0}/resourceGroups/{1}' -f $script:Fixture.Scenario.context.subscriptionId, $group
                $own = @($scopeRefs | Where-Object { [string]::Equals(([string]$_.resourceId).TrimEnd('/'), $groupId, [System.StringComparison]::OrdinalIgnoreCase) })
                $own.Count | Should -Be 1 -Because "exactly one scope-level ref for $groupId must exist before the creating call"
                $own[0].PSObject.Properties['requestedAt'] | Should -Not -BeNullOrEmpty -Because 'the ref carries requestedAt before the call'
                # The suite v2.3: whole seconds or a fraction of a second, as the timestamp definition of the restore-provider-result contract allows and as a round-trip format writes it.
                Test-SuiteRequestedAt -Text $own[0].requestedAt | Should -BeTrue -Because "requestedAt is '$($own[0].requestedAt)', which is no ISO 8601 UTC instant ending in the letter Z"
                $own[0].PSObject.Properties['jobId'] | Should -BeNullOrEmpty -Because 'only the creating call returns the job id'
            }
        }

        It 'adds the jobId to that same ref and hands over one such ref per target group' -Skip:(-not $script:IsServiceNamed) {
            $creatingMethod = Get-SuiteCreatingMethod -Fixture $script:Fixture
            $jobPut = @($run.Arm.Log | Where-Object { $_.Method -ceq $creatingMethod -and [regex]::IsMatch($(if ($creatingMethod -ceq 'POST') { $_.Url } else { $_.Path }), $script:JobPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) })
            $jobName = $(if ($creatingMethod -ceq 'POST') { [string]$script:Fixture.Scenario.service.jobId } else { ($jobPut[0].Path.TrimEnd('/') -split '/')[-1] })
            foreach ($group in @($script:Fixture.Scenario.service.targetGroups)) {
                $groupId = '/subscriptions/{0}/resourceGroups/{1}' -f $script:Fixture.Scenario.context.subscriptionId, $group
                foreach ($refs in @(@($context.Restore.CleanupRefs), @($run.Result.cleanupRefs))) {
                    $own = @($refs | Where-Object { [string]::Equals(([string]$_.resourceId).TrimEnd('/'), $groupId, [System.StringComparison]::OrdinalIgnoreCase) })
                    $own.Count | Should -Be 1 -Because "exactly one scope-level ref for $groupId is recorded and handed over"
                    $own[0].PSObject.Properties['jobId'] | Should -Not -BeNullOrEmpty -Because 'the job id is added to the ref once the creating call returns it'
                    [string]$own[0].jobId | Should -BeExactly $jobName
                }
            }
        }
    }

    Context 'an unavailable pre-flight: <Name>' -ForEach $script:UnavailableCase {

        BeforeAll {
            if ($Index -lt 0) { throw 'The fixture declares no scenario of the kind that this part of the suite needs.' }
            $script:Ran.Add('unavailable')
            $run = Invoke-SuiteScenario -Suite $script:Suite -Fixture $script:Fixture -Scenario $script:Fixture.Scenario.scenarios[$Index]
        }

        It 'returns an unavailable pre-flight, no recovery point and no timing' {
            $run.Error | Should -BeNullOrEmpty -Because 'an unavailable pre-flight is an answer, not a failure'
            $check = Test-SuiteSchema -Value $run.Result -Schema $script:C203Schema
            $check.Valid | Should -BeTrue -Because $check.Message
            @(@($run.Result.preflight.checks) | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -BeGreaterThan 0
            $run.Result.recoveryPoint | Should -BeNullOrEmpty
            foreach ($name in @('requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt')) { $run.Result.$name | Should -BeNullOrEmpty -Because "$name is null when the restore did not start" }
        }

        It 'creates nothing and hands over no ref' {
            $writes = @(Get-SuiteWriteCall -Arm $run.Arm)
            $writes | Should -BeNullOrEmpty -Because (@($writes | ForEach-Object { '{0} {1}' -f $_.Method, $_.Path }) -join '; ')
            $run.Arm.Created.Count | Should -Be 0
            @($run.Context.Restore.CleanupRefs) | Should -BeNullOrEmpty
            @($run.Result.cleanupRefs) | Should -BeNullOrEmpty
            @($run.Result.restoredRefs) | Should -BeNullOrEmpty
        }
    }

    Context 'an incomplete restore: <Name>' -ForEach $script:IncompleteCase -Skip:$script:RestoreDeclines {

        BeforeAll {
            if ($Index -lt 0) { throw 'The fixture declares no scenario of the kind that this part of the suite needs.' }
            $script:Ran.Add($Kind)
            $run = Invoke-SuiteScenario -Suite $script:Suite -Fixture $script:Fixture -Scenario $script:Fixture.Scenario.scenarios[$Index]
            $partial = $(if ($null -ne $run.Error -and $null -ne $run.Error.Exception.PSObject.Properties['Result']) { $run.Error.Exception.Result } else { $null })
            $remaining = @(Get-SuiteIdSet -Id @($run.Arm.Resources.Keys))
        }

        It 'meets every fault and hook that its scenario names' {
            foreach ($fault in @($run.Arm.Faults)) { $fault.Remaining | Should -BeLessThan $fault.Times -Because "the fault on $($fault.Method) $($fault.Pattern) was never met, so the scenario did not happen" }
            foreach ($hook in @($run.Arm.Hooks)) { $hook.Fired | Should -BeGreaterThan 0 -Because "the hook after $($hook.Pattern) never ran, so the scenario did not happen" }
        }

        It 'creates something before it fails' {
            if ($script:CreationOptional -and $run.Arm.Created.Count -eq 0) {
                Set-ItResult -Skipped -Because 'the fixture says that creation is optional (expected.creation) and the provider made nothing that ARM can see before it failed'
                return
            }
            $run.Arm.Created.Count | Should -BeGreaterThan 0 -Because 'a failure before anything was created proves nothing about cleanup'
        }

        It 'raises RestoreProviderError with a valid partial result' {
            $run.Error | Should -Not -BeNullOrEmpty -Because 'the provider must not hide a failure'
            $run.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
            $partial | Should -Not -BeNullOrEmpty
            $check = Test-SuiteSchema -Value $partial -Schema $script:C203Schema
            $check.Valid | Should -BeTrue -Because $check.Message
            [string]$partial.failure.reason | Should -Not -BeNullOrEmpty
        }

        It 'removes everything it created in its own finally block' -Skip:($Kind -ceq 'delete-refused') {
            # The suite v2.3: a start that cannot be confirmed (the answer is lost, or the deadline passes right after the creating call) is never adopted or removed blindly: the check below runs instead.
            if ($Unconfirmed) {
                Set-ItResult -Skipped -Because "the scenario declares unconfirmedStart, so what the service may have made is left to the cleanup and the next two checks judge it: $UnconfirmedReason"
                return
            }
            foreach ($creation in @(Get-SuiteExpectedGone -Arm $run.Arm -ExemptPattern $script:JobPattern)) {
                ($remaining -contains $creation.Id.TrimEnd('/').ToLowerInvariant()) | Should -BeFalse -Because "$($creation.Id) is still there after the failure"
                $own = @(Get-SuiteRemoval -Arm $run.Arm -Id $creation.Id | Where-Object { $_.Phase -ceq 'run' -and $_.Via -contains 'Invoke-RestoreCleanup' })
                $own.Count | Should -BeGreaterThan 0 -Because "$($creation.Id) was removed by the framework, not by the provider's own finally block (a provider with no cleanup of its own is saved only by the second line of defence)"
            }
        }

        It 'leaves to the cleanup what it could not prove: it removes only through its own finally block, and a ref or the report that its scenario declares says what stays' -Skip:(-not $Unconfirmed) {
            $reported = $ReportsFailure.Length -gt 0 -or $ReportsFinding.Length -gt 0
            foreach ($creation in @(Get-SuiteExpectedGone -Arm $run.Arm -ExemptPattern $script:JobPattern)) {
                if ($remaining -contains $creation.Id.TrimEnd('/').ToLowerInvariant()) {
                    # What stays is told by a ref that stands for it or, when the scenario declares what the provider reports (the twin's TTL removes the rest), by that report, which the next check judges.
                    if ($reported) { continue }
                    $covering = @(@($partial.cleanupRefs) | Where-Object { Test-SuiteRefStandsFor -Arm $run.Arm -Ref $_ -Creation $creation })
                    $covering.Count | Should -BeGreaterThan 0 -Because "$($creation.Id) was left to the cleanup, no ref of the partial result stands for it and the scenario declares no reportsFailure or reportsFinding, so nobody can find it"
                }
                else {
                    $own = @(Get-SuiteRemoval -Arm $run.Arm -Id $creation.Id | Where-Object { $_.Phase -ceq 'run' -and $_.Via -contains 'Invoke-RestoreCleanup' })
                    $own.Count | Should -BeGreaterThan 0 -Because "$($creation.Id) was removed, but not through the cleanup path of the provider's own finally block: a start that cannot be confirmed is never removed blindly"
                }
            }
        }

        It 'reports what its scenario declares for a start that it could not confirm' -Skip:(-not $Unconfirmed -or ($ReportsFailure.Length -eq 0 -and $ReportsFinding.Length -eq 0)) {
            if ($ReportsFailure.Length -gt 0) { [string]$partial.failure.reason | Should -BeExactly $ReportsFailure -Because "the scenario declares that the provider ends with the failure $ReportsFailure when it cannot confirm the start" }
            if ($ReportsFinding.Length -gt 0) {
                $found = @(@($partial.findings) | Where-Object { $null -ne $_ -and [string]$_.id -ceq $ReportsFinding })
                $found.Count | Should -BeGreaterThan 0 -Because "the scenario declares that the provider reports the finding $ReportsFinding when it cannot confirm the start, and the partial result holds: $(@(@($partial.findings) | ForEach-Object { [string]$_.id }) -join ', ')"
            }
        }

        It 'sends no write that its scenario does not allow while it leaves an unconfirmed start to the cleanup' -Skip:(-not $Unconfirmed) {
            $writes = @(Get-SuiteWriteCall -Arm $run.Arm -PathPrefix (Get-SuiteSourcePrefix -Fixture $script:Fixture) -ExceptSourceTrigger)
            $problems = @($writes | ForEach-Object { 'a write toward a source scope: {0} {1}' -f $_.Method, $_.Path })
            $problems += @(Get-SuitePostCountProblem -Arm $run.Arm)
            if (@(Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $script:Fixture.Scenario -Name 'service') -Name 'bystanders' -Default @()).Count -gt 0) { $problems += @(Get-SuiteBystanderWrite -Fixture $script:Fixture -Arm $run.Arm | ForEach-Object { 'a write toward a bystander: {0} {1}' -f $_.Method, $_.Path }) }
            $problems | Should -BeNullOrEmpty -Because ($problems -join '; ')
        }

        It 'keeps the refs it could not remove in the cleanupRefs of the partial result' -Skip:($Kind -cne 'delete-refused') {
            $left = @(Get-SuiteExpectedGone -Arm $run.Arm -ExemptPattern $script:JobPattern | Where-Object { $remaining -contains $_.Id.TrimEnd('/').ToLowerInvariant() })
            if ($script:CreationOptional -and $left.Count -eq 0) {
                Set-ItResult -Skipped -Because 'the fixture says that creation is optional (expected.creation) and nothing that ARM can see was left'
                return
            }
            $left.Count | Should -BeGreaterThan 0 -Because 'the scenario refuses a delete, so something must be left'
            foreach ($creation in $left) {
                $covering = @(@($partial.cleanupRefs) | Where-Object { Test-SuiteRefStandsFor -Arm $run.Arm -Ref $_ -Creation $creation })
                $covering.Count | Should -BeGreaterThan 0 -Because "$($creation.Id) is still there and no ref of the partial result stands for it"
            }
        }

        It 'removes exactly what the job lists and leaves the group and its other resources' -Skip:(-not $script:IsServiceNamed -or $Kind -ceq 'delete-refused') {
            $keep = @(Get-SuiteSourceResource -Fixture $script:Fixture | ForEach-Object { [string]$_.Id })
            $keep += @(@(Get-SuiteMember -InputObject $script:Fixture.Scenario.service -Name 'bystanders' -Default @()) | ForEach-Object { [string]$_.id })
            foreach ($id in $keep) { ($remaining -contains ([string]$id).TrimEnd('/').ToLowerInvariant()) | Should -BeTrue -Because "$id was removed, and it is not the restore's" }
        }
    }

    # The suite v2.3: a provider that never restores in this phase, by design (expected.restore: declines), shows a run that ends with the failure that its scenario declares. The pre-flight passes, the provider
    # ends the run with a failure, which the framework raises as RestoreProviderError, and nothing was created: what only a restore can show is skipped, and what holds for every provider is judged.
    Context 'a declined restore: <Name>' -ForEach $script:DeclinedCase -Skip:(-not $script:RestoreDeclines) {

        BeforeAll {
            if ($Index -lt 0) { throw 'The fixture declares no scenario of the kind that this part of the suite needs.' }
            $script:Ran.Add('declined')
            $run = Invoke-SuiteScenario -Suite $script:Suite -Fixture $script:Fixture -Scenario $script:Fixture.Scenario.scenarios[$Index]
            $partial = $(if ($null -ne $run.Error -and $null -ne $run.Error.Exception.PSObject.Properties['Result']) { $run.Error.Exception.Result } else { $null })
        }

        It 'raises RestoreProviderError with a valid partial result and the failure that its scenario declares' {
            $run.Error | Should -Not -BeNullOrEmpty -Because 'the pre-flight passed and the provider ends its run with a failure, which the framework raises; no error means that the provider restored or that its pre-flight was unavailable'
            $run.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
            $partial | Should -Not -BeNullOrEmpty
            $check = Test-SuiteSchema -Value $partial -Schema $script:C203Schema
            $check.Valid | Should -BeTrue -Because $check.Message
            [string]$partial.failure.reason | Should -Not -BeNullOrEmpty
            if ($ReportsFailure.Length -gt 0) { [string]$partial.failure.reason | Should -BeExactly $ReportsFailure -Because "the scenario declares that the provider ends with the failure $ReportsFailure" }
        }

        It 'creates nothing and hands over no ref' {
            $writes = @(Get-SuiteWriteCall -Arm $run.Arm)
            $writes | Should -BeNullOrEmpty -Because (@($writes | ForEach-Object { '{0} {1}' -f $_.Method, $_.Path }) -join '; ')
            $run.Arm.Created.Count | Should -Be 0
            @($run.Context.Restore.CleanupRefs) | Should -BeNullOrEmpty
            @($partial.cleanupRefs) | Should -BeNullOrEmpty
            @($partial.restoredRefs) | Should -BeNullOrEmpty
        }
    }
}

Describe 'the scenarios of the fixture' {
    It 'ran at least one scenario of the fixture, so the other checks were exercised' {
        $script:Ran.Count | Should -BeGreaterThan 0 -Because 'nothing ran: no provider, no fixture or no scenario'
        $shown = $(if ($script:RestoreMode -ceq 'declines') { 'declined' } else { 'completed' })
        ($script:Ran -ccontains $shown) | Should -BeTrue -Because "the $shown restore did not run"
    }
}
