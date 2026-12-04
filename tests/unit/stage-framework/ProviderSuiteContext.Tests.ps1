#Requires -Version 7.4
#Requires -Modules Pester

# the context that the generic restore-provider suite builds BY HAND and the context that
# New-StageContext builds, compared for every scenario of the suite.
#
# Why: the suite (tests/stage-framework/provider-suite/SuiteSupport.ps1, New-SuiteContext) never imports the stage orchestrator, so it builds each scenario's context itself and
# lays the scenario's `extension` object over the defaults of the restore keys after checking only that it is an object. The constructor refuses an unknown key and a value
# of the wrong type; this test checks that rule and the parity of the two contexts. Without it the conformance gate of every restore provider would run on a context that
# nothing proves equal to what the drill driver builds.
#
# What it does, for each fixture directory of the suite (the scenario.json whose `context` New-SuiteContext reads; the 22 entries of its `scenarios[]` all get that
# context): builds the context with New-SuiteContext and with New-StageContext from the same inputs (the run id, the subscription, the region, the source and twin
# groups, the manifest and the `extension` object, the extension handed over as the scenario holds it) and
#   1. fails NAMING THE KEY when the constructor refuses an `extension` key or value of the scenario (the refusal rule of the constructor);
#   2. checks the hand-built context against stage-surface.json, which was committed before the constructor (the 18 members of the stage context; the restore keys of the
#      extension with their defaults), so the expected values are not computed by either function;
#   3. compares the two contexts member by member (names, order, type and value, and the members of the objects inside), and fails on every difference that the table
#      of allowed differences does not name. An allowed difference is a row with its path, its aspect, the exact value of each side and its reason; a row that no
#      scenario shows is stale and fails too.
# It also drives the same functions with extensions that no scenario holds yet (the keys that a later restore group will set, and every kind of refusal), and checks the comparison
# itself against objects that differ in one known way. The test calls the real constructor (no mock of it); the twin network comes from Stage 1's data.twin.vnetId,
# so the constructor reads nothing, and `az` is blocked (the offline guard and a function that throws).

BeforeDiscovery {
    $script:RepoRootForDiscovery = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $fixtureRoot = Join-Path $script:RepoRootForDiscovery 'tests' 'stage-framework' 'fixtures' 'restore' 'provider-suite'
    $script:ScenarioCase = @(
        if (Test-Path -LiteralPath $fixtureRoot) {
            foreach ($directory in @(Get-ChildItem -LiteralPath $fixtureRoot -Directory | Sort-Object -Property Name)) { @{ Scenario = $directory.Name; Directory = $directory.FullName } }
        }
    )

    # label | the extension object of a scenario | the key that the refusal must name. A value is typed here, as a hashtable literal types it; ConvertFrom-Json would give a number as [long].
    $script:RefusalCase = @(
        @{ Name = 'a key that is renamed (a mutant of the refusal rule)'; Key = 'TtlMinute'; Extension = @{ TtlMinute = [int]480 } }
        @{ Name = 'a key in another letter case'; Key = 'ttlMinutes'; Extension = @{ ttlMinutes = [int]480 } }
        @{ Name = 'a key of the functional stage'; Key = 'AddressPrefixes'; Extension = @{ AddressPrefixes = @('10.0.0.0/16') } }
        @{ Name = 'a key of the score stage'; Key = 'StageResults'; Extension = @{ StageResults = 'results' } }
        @{ Name = 'TtlMinutes as text'; Key = 'TtlMinutes'; Extension = @{ TtlMinutes = '480' } }
        @{ Name = 'TtlMinutes as a [long] (what ConvertFrom-Json gives for 480)'; Key = 'TtlMinutes'; Extension = @{ TtlMinutes = [long]480 } }
        @{ Name = 'TtlMinutes as a [long] that does not fit an [int]'; Key = 'TtlMinutes'; Extension = @{ TtlMinutes = [long]2147483648 } }
        @{ Name = 'TtlMinutes as a [double]'; Key = 'TtlMinutes'; Extension = @{ TtlMinutes = [double]480.5 } }
        @{ Name = 'TtlMinutes 29'; Key = 'TtlMinutes'; Extension = @{ TtlMinutes = [int]29 } }
        @{ Name = 'TtlMinutes 1441'; Key = 'TtlMinutes'; Extension = @{ TtlMinutes = [int]1441 } }
        @{ Name = 'OssSubstrate as a number'; Key = 'OssSubstrate'; Extension = @{ OssSubstrate = [int]5 } }
        @{ Name = 'OssSubstrate local-container'; Key = 'OssSubstrate'; Extension = @{ OssSubstrate = 'local-container' } }
        @{ Name = 'OssSubstrate FIXTURE in capitals'; Key = 'OssSubstrate'; Extension = @{ OssSubstrate = 'FIXTURE' } }
        @{ Name = 'OssFixtureDir as a number'; Key = 'OssFixtureDir'; Extension = @{ OssFixtureDir = [int]5 } }
        @{ Name = 'OssFixtureDir of 261 characters'; Key = 'OssFixtureDir'; Extension = @{ OssFixtureDir = ('f' * 261) } }
        @{ Name = 'OssTestRepositoryGroup as a list'; Key = 'OssTestRepositoryGroup'; Extension = @{ OssTestRepositoryGroup = @('rg-test') } }
        @{ Name = 'OssTestRepositoryGroup of 91 characters'; Key = 'OssTestRepositoryGroup'; Extension = @{ OssTestRepositoryGroup = ('g' * 91) } }
    )

    # label | the extension object of a scenario, 'absent' for a scenario that has no `extension` member (no -Extension is passed, every key has its default).
    $script:AcceptedCase = @(
        @{ Name = 'a scenario with no extension member, so that every key has its default'; Extension = 'absent' }
        @{ Name = 'an empty extension object'; Extension = @{} }
        @{ Name = 'TtlMinutes 30, the lowest'; Extension = @{ TtlMinutes = [int]30 } }
        @{ Name = 'TtlMinutes 1440, the highest'; Extension = @{ TtlMinutes = [int]1440 } }
        @{ Name = 'OssSubstrate fixture'; Extension = @{ OssSubstrate = 'fixture' } }
        @{ Name = 'OssFixtureDir of 260 characters'; Extension = @{ OssFixtureDir = ('f' * 260) } }
        @{ Name = 'OssTestRepositoryGroup of 90 characters'; Extension = @{ OssTestRepositoryGroup = ('g' * 90) } }
        @{ Name = 'all four keys of the restore stage'; Extension = @{ TtlMinutes = [int]60; OssSubstrate = 'fixture'; OssFixtureDir = 'canned'; OssTestRepositoryGroup = 'rg-test' } }
    )

    # label | the number as ConvertFrom-Json reads it, a [long] | the type that the hand-built context must carry. The first two are the last numbers that fit an [int], the other two the first that
    # do not. The constructor refuses all four (they are outside 30 to 1440), whatever their type and with the same message, so no refusal row can show the edge of the [int] range: only the type that
    # the hand-built context carries can.
    $script:IntegerEdgeCase = @(
        @{ Name = '2147483647, the highest number that fits an [int]'; Number = [long]2147483647; Type = 'System.Int32' }
        @{ Name = '-2147483648, the lowest number that fits an [int]'; Number = [long]-2147483648; Type = 'System.Int32' }
        @{ Name = '2147483648, the first number above the [int] range'; Number = [long]2147483648; Type = 'System.Int64' }
        @{ Name = '-2147483649, the first number below the [int] range'; Number = [long]-2147483649; Type = 'System.Int64' }
    )

    # label | the change that is made to a copy of a constructed context | where the comparison must find the difference | its aspect. None gives a copy that is equal.
    $script:ComparerCase = @(
        @{ Name = 'a copy that is equal'; Change = 'none'; Path = 'none'; Aspect = 'none' }
        @{ Name = 'a member that the first object lacks'; Change = 'drop-member'; Path = 'PriorResults'; Aspect = 'presence' }
        @{ Name = 'a member that only the first object has'; Change = 'add-member'; Path = 'TenantId'; Aspect = 'presence' }
        @{ Name = 'a member of an object inside that the first object lacks'; Change = 'drop-inner'; Path = 'Restore.CleanupRefs'; Aspect = 'presence' }
        @{ Name = 'a value inside an object that differs'; Change = 'twin-region'; Path = 'Twin.Region'; Aspect = 'value' }
        @{ Name = 'a number that is a [long] where the other is an [int]'; Change = 'ttl-long'; Path = 'Extension.TtlMinutes'; Aspect = 'type' }
        @{ Name = 'a number that differs'; Change = 'ttl-value'; Path = 'Extension.TtlMinutes'; Aspect = 'value' }
        @{ Name = 'an empty list of another type'; Change = 'shapes-type'; Path = 'WorkloadShapes'; Aspect = 'type' }
        @{ Name = 'a list that differs'; Change = 'shapes-value'; Path = 'WorkloadShapes'; Aspect = 'value' }
        @{ Name = 'a member that stands in another place'; Change = 'move-stage'; Path = 'none'; Aspect = 'order' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:PhaseRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework'
    $script:SuiteDir = Join-Path $script:PhaseRoot 'provider-suite'
    $script:FixtureRoot = Join-Path $script:PhaseRoot 'fixtures' 'restore' 'provider-suite'
    $script:ProviderDir = Join-Path $script:PhaseRoot 'mock-providers' 'providers'
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:Surface = Get-Content -LiteralPath (Join-Path $script:PhaseRoot 'fixtures' 'surface' 'stage-surface.json') -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20

    . (Join-Path $script:PhaseRoot '_common.ps1')
    . (Join-Path $script:PhaseRoot 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    . (Join-Path $script:SuiteDir 'SuiteSupport.ps1')

    # What this file changes in the process, and gives back in AfterAll (CI runs every file of tests/unit in ONE Pester process): the offline guard, the names of the modules that
    # were loaded before this file loaded anything, and a function that stands in front of az.
    $script:Guard = Enter-OfflineEnvironment
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:PriorAz = $(if (Test-Path -LiteralPath 'Function:\az') { (Get-Item -LiteralPath 'Function:\az').Definition } else { $null })
    function global:az { throw 'az was called by a test that must never call it' }
    Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1') -ErrorAction Stop

    # The folder that both contexts are given: the constructor refuses an empty one and stores a full path; it never creates the folder, and this file does not either.
    $script:ArtifactsDir = [System.IO.Path]::GetFullPath((Join-Path ([System.IO.Path]::GetTempPath()) 'forge-r55-artifacts'))

    # A scenario of this file's own, for the rows that test the comparison and the refusal rule: they read no fixture directory of the suite, so that a lost or a faulty directory is
    # reported by the tests on the scenarios and by nothing else. Its values are written out; the extension is set by each row.
    $script:LiteralFixture = [pscustomobject]@{
        Dir       = ''
        Scenario  = ConvertFrom-Json -InputObject '{ "context": { "runId": "dr-20261022-0a1b2c3d", "subscriptionId": "00000000-0000-0000-0000-000000000003", "region": "westus", "sourceCellRg": "rg-bcdr-cell-k1", "twinRg": "rg-twin" } }'
        Faults    = @{}
        Responses = @()
        Problems  = @()
    }

    function Get-ValueTypeName {
        param([AllowNull()][object]$Value)
        if ($null -eq $Value) { return 'null' }
        $Value.GetType().FullName
    }

    function Get-ValueText {
        # A value as JSON text. A [long] and an [int] have the same text, which is why the type is compared as well.
        param([AllowNull()][object]$Value)
        ConvertTo-Json -InputObject $Value -Depth 10 -Compress
    }

    function Test-ContextObject {
        param([AllowNull()][object]$Value)
        [string]::Equals((Get-ValueTypeName -Value $Value), 'System.Management.Automation.PSCustomObject', [System.StringComparison]::Ordinal)
    }

    function Get-ContextDifference {
        # The differences between two objects, member by member and, inside an object, member by member again: { Path, Aspect, Hand, Built } with the aspect presence, order, type or value.
        param([Parameter(Mandatory)][object]$Hand, [Parameter(Mandatory)][object]$Built, [string]$Path = '')

        $handNames = [string[]]@($Hand.PSObject.Properties | ForEach-Object { $_.Name })
        $builtNames = [string[]]@($Built.PSObject.Properties | ForEach-Object { $_.Name })
        $handSet = [System.Collections.Generic.HashSet[string]]::new($handNames, [System.StringComparer]::Ordinal)
        $builtSet = [System.Collections.Generic.HashSet[string]]::new($builtNames, [System.StringComparer]::Ordinal)
        foreach ($name in $handNames) {
            if (-not $builtSet.Contains($name)) { [pscustomobject]@{ Path = $(if ($Path.Length -gt 0) { "$Path.$name" } else { $name }); Aspect = 'presence'; Hand = 'present'; Built = 'absent' } }
        }
        foreach ($name in $builtNames) {
            if (-not $handSet.Contains($name)) { [pscustomobject]@{ Path = $(if ($Path.Length -gt 0) { "$Path.$name" } else { $name }); Aspect = 'presence'; Hand = 'absent'; Built = 'present' } }
        }
        $builtCommon = [string[]]@($builtNames | Where-Object { $handSet.Contains($_) })
        $handCommon = [string[]]@($handNames | Where-Object { $builtSet.Contains($_) })
        if (-not [string]::Equals(($handCommon -join ','), ($builtCommon -join ','), [System.StringComparison]::Ordinal)) {
            [pscustomobject]@{ Path = $Path; Aspect = 'order'; Hand = ($handCommon -join ','); Built = ($builtCommon -join ',') }
        }
        foreach ($name in $builtCommon) {
            $handValue = $Hand.PSObject.Properties[$name].Value
            $builtValue = $Built.PSObject.Properties[$name].Value
            $childPath = $(if ($Path.Length -gt 0) { "$Path.$name" } else { $name })
            if ((Test-ContextObject -Value $handValue) -and (Test-ContextObject -Value $builtValue)) { Get-ContextDifference -Hand $handValue -Built $builtValue -Path $childPath; continue }
            $handType = Get-ValueTypeName -Value $handValue
            $builtType = Get-ValueTypeName -Value $builtValue
            $handText = Get-ValueText -Value $handValue
            $builtText = Get-ValueText -Value $builtValue
            # A null against a value is one difference, of value: its type is 'null' by definition.
            $oneIsNull = ($null -eq $handValue) -ne ($null -eq $builtValue)
            if (-not $oneIsNull -and -not [string]::Equals($handType, $builtType, [System.StringComparison]::Ordinal)) { [pscustomobject]@{ Path = $childPath; Aspect = 'type'; Hand = $handType; Built = $builtType } }
            if (-not [string]::Equals($handText, $builtText, [System.StringComparison]::Ordinal)) { [pscustomobject]@{ Path = $childPath; Aspect = 'value'; Hand = $handText; Built = $builtText } }
        }
    }

    function Format-ContextDifference {
        param([Parameter(Mandatory)][object]$Difference)
        $where = $(if ($Difference.Path.Length -gt 0) { $Difference.Path } else { '(the order of the members)' })
        '{0} [{1}]: hand-built {2}, constructor {3}' -f $where, $Difference.Aspect, $Difference.Hand, $Difference.Built
    }

    function Get-AllowedDifference {
        # The differences that are allowed, with the exact value on each side. The value of the constructor is the id that this test hands over as the network of Stage 1, so it is not computed by the constructor.
        param([Parameter(Mandatory)][string]$SubscriptionId, [Parameter(Mandatory)][string]$TwinRg)
        $network = "/subscriptions/$SubscriptionId/resourceGroups/$TwinRg/providers/Microsoft.Network/virtualNetworks/vnet-twin"
        @(
            [pscustomobject]@{
                Path   = 'Twin.VnetId'
                Aspect = 'value'
                Hand   = 'null'
                Built  = (ConvertTo-Json -InputObject $network -Compress)
                Reason = 'The suite never imports the stage orchestrator, so it cannot call Resolve-TwinContext, the one source of Twin.VnetId (the data.twin.vnetId of Stage 1, else one read of the virtual networks of the twin group). The suite''s providers read the network from the canned reads of the fixture, never from the context.'
            }
        )
    }

    function Get-UnallowedDifference {
        # The differences that no row of the table names: a row matches by path, aspect and the exact value of both sides.
        param([AllowEmptyCollection()][object[]]$Difference = @(), [AllowEmptyCollection()][object[]]$Allowed = @())
        foreach ($found in $Difference) {
            $named = @($Allowed | Where-Object {
                    [string]::Equals($_.Path, $found.Path, [System.StringComparison]::Ordinal) -and [string]::Equals($_.Aspect, $found.Aspect, [System.StringComparison]::Ordinal) -and
                    [string]::Equals($_.Hand, $found.Hand, [System.StringComparison]::Ordinal) -and [string]::Equals($_.Built, $found.Built, [System.StringComparison]::Ordinal)
                })
            if ($named.Count -eq 0) { $found }
        }
    }

    function Compare-NameSet {
        # The names that are missing from a list and the names that it has too many, compared ordinally.
        param([AllowEmptyCollection()][string[]]$Expected = @(), [AllowEmptyCollection()][string[]]$Actual = @())
        $expectedSet = [System.Collections.Generic.HashSet[string]]::new($Expected, [System.StringComparer]::Ordinal)
        $actualSet = [System.Collections.Generic.HashSet[string]]::new($Actual, [System.StringComparer]::Ordinal)
        [pscustomobject]@{ Missing = [string[]]@($Expected | Where-Object { -not $actualSet.Contains($_) }); Extra = [string[]]@($Actual | Where-Object { -not $expectedSet.Contains($_) }) }
    }

    function New-TwinPlaceholder {
        # Stage 1's answer as far as the constructor reads it: the network of the twin group. With it the constructor reads nothing from Azure.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$SubscriptionId, [Parameter(Mandatory)][string]$TwinRg)
        [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "/subscriptions/$SubscriptionId/resourceGroups/$TwinRg/providers/Microsoft.Network/virtualNetworks/vnet-twin" } } }
    }

    function Get-ConstructorOutcome {
        # What New-StageContext gives for the inputs that the suite reads from a fixture. ConvertFrom-Json gives every integer as a [long] and the constructor wants an [int], as a PowerShell literal is one:
        # with -ReadIntegersAsInt an integer of the extension that fits an [int] is read as one before the call, as the live code that calls the constructor writes it, and any other value is handed over as it
        # is, so that it is refused naming the key. The rows of this file that type their values do not use the switch. The result is the context, or the refusal and its message.
        param([Parameter(Mandatory)][pscustomobject]$Fixture, [switch]$ReadIntegersAsInt)
        $source = $Fixture.Scenario.context
        $arguments = @{
            Stage          = 'restore'
            RunId          = [string]$source.runId
            SubscriptionId = [string]$source.subscriptionId
            Region         = [string]$source.region
            SourceCellRg   = [string]$source.sourceCellRg
            TwinRg         = [string]$source.twinRg
            CellType       = 'validation-twin'
            ArtifactsDir   = $script:ArtifactsDir
            Stage1Result   = (New-TwinPlaceholder -SubscriptionId ([string]$source.subscriptionId) -TwinRg ([string]$source.twinRg))
        }
        $manifest = Get-SuiteMember -InputObject $Fixture.Scenario -Name 'manifest'
        if ($null -ne $manifest) { $arguments['Manifest'] = $manifest }
        $given = Get-SuiteMember -InputObject $source -Name 'extension'
        if ($given -is [pscustomobject]) {
            $table = @{}
            foreach ($property in $given.PSObject.Properties) {
                # A statement and not $(if ...): a subexpression hands a list of one item back as the item.
                $value = $property.Value
                if ($ReadIntegersAsInt -and $value -is [long] -and $value -ge [int]::MinValue -and $value -le [int]::MaxValue) { $value = [int]$value }
                $table[$property.Name] = $value
            }
            $arguments['Extension'] = $table
        }
        try { [pscustomobject]@{ Context = (New-StageContext @arguments); Refusal = '' } }
        catch { [pscustomobject]@{ Context = $null; Refusal = $_.Exception.Message } }
    }

    function Get-ContextCase {
        # Both contexts of one fixture, the differences between them and the allowed ones. The hand-built context is given the extension as the suite reads it; the constructor is given the same values
        # (-ReadIntegersAsInt: the integers as the constructor wants them, see Get-ConstructorOutcome), so a number that the suite keeps as a [long] shows up as a difference of type.
        param([Parameter(Mandatory)][pscustomobject]$Fixture, [switch]$ReadIntegersAsInt)
        $hand = New-SuiteContext -Fixture $Fixture -ArtifactsDir $script:ArtifactsDir
        $built = Get-ConstructorOutcome -Fixture $Fixture -ReadIntegersAsInt:$ReadIntegersAsInt
        $source = $Fixture.Scenario.context
        $allowed = @(Get-AllowedDifference -SubscriptionId ([string]$source.subscriptionId) -TwinRg ([string]$source.twinRg))
        $difference = @()
        if ($null -ne $built.Context) { $difference = @(Get-ContextDifference -Hand $hand -Built $built.Context) }
        [pscustomobject]@{ Fixture = $Fixture; Hand = $hand; Built = $built; Difference = $difference; Allowed = $allowed; Unallowed = @(Get-UnallowedDifference -Difference $difference -Allowed $allowed) }
    }

    function New-SyntheticFixture {
        # A fixture that is a copy of a real one with another `extension` ('absent' removes the member), as New-SuiteContext and the constructor read it.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][pscustomobject]$Base, [Parameter(Mandatory)][object]$Extension)
        $scenario = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Base.Scenario -Depth 20)
        if ($Extension -is [string]) { $scenario.context.PSObject.Properties.Remove('extension') }
        else {
            $object = [pscustomobject]@{}
            foreach ($key in @($Extension.Keys)) { Add-Member -InputObject $object -NotePropertyName ([string]$key) -NotePropertyValue $Extension[$key] }
            Add-Member -InputObject $scenario.context -NotePropertyName 'extension' -NotePropertyValue $object -Force
        }
        [pscustomobject]@{ Dir = $Base.Dir; Scenario = $scenario; Faults = @{}; Responses = @(); Problems = @() }
    }

    function Assert-ExtensionAccepted {
        # The refusal rule of the constructor as a check: it throws, naming the key, when the constructor refuses the extension of a scenario.
        param([Parameter(Mandatory)][pscustomobject]$Case, [string]$Name = '')
        if ($Case.Built.Refusal.Length -gt 0) {
            throw "New-StageContext refuses the extension of the scenario $Name, which New-SuiteContext accepts: $($Case.Built.Refusal)"
        }
    }

    function Copy-ContextObject {
        # A copy of a context: every object inside is a new object, a list and a scalar are the same value.
        param([AllowNull()][object]$Value)
        if (-not (Test-ContextObject -Value $Value)) { return , $Value }
        $copy = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) { $copy[$property.Name] = Copy-ContextObject -Value $property.Value }
        [pscustomobject]$copy
    }

    function Edit-ContextCopy {
        # A copy of a constructed context with one known change, for the check of the comparison itself.
        param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Change)
        $copy = Copy-ContextObject -Value $Context
        switch ($Change) {
            'none' { }
            'drop-member' { [void]$copy.PSObject.Properties.Remove('PriorResults') }
            'add-member' { Add-Member -InputObject $copy -NotePropertyName 'TenantId' -NotePropertyValue '' }
            'drop-inner' { [void]$copy.Restore.PSObject.Properties.Remove('CleanupRefs') }
            'twin-region' { $copy.Twin.Region = 'anotherregion' }
            'ttl-long' { $copy.Extension.TtlMinutes = [long]$copy.Extension.TtlMinutes }
            'ttl-value' { $copy.Extension.TtlMinutes = [int]$copy.Extension.TtlMinutes + 1 }
            'shapes-type' { $copy.WorkloadShapes = [object[]]@() }
            'shapes-value' { $copy.WorkloadShapes = [string[]]@('vm-disk') }
            'move-stage' {
                $moved = [ordered]@{ Stage = $copy.Stage }
                foreach ($property in $copy.PSObject.Properties) { if (-not [string]::Equals($property.Name, 'Stage', [System.StringComparison]::Ordinal)) { $moved[$property.Name] = $property.Value } }
                $copy = [pscustomobject]$moved
            }
            default { throw "Unknown change '$Change'." }
        }
        $copy
    }
}

AfterAll {
    # Function:\az and not Function:\global:az, which removes nothing and says nothing; a function that was there before this file is given back.
    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    if ($null -ne $script:PriorAz) { Set-Item -Path 'Function:\global:az' -Value ([scriptblock]::Create($script:PriorAz)) }
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
    Exit-OfflineEnvironment -State $script:Guard
}

Describe 'the scenarios of the provider suite' {

    It 'are found: at least one, and one for each good provider that the suite runs, no more and no fewer' {
        $names = [string[]]@(Get-ChildItem -LiteralPath $script:FixtureRoot -Directory | ForEach-Object { $_.Name })
        $names.Count | Should -BeGreaterThan 0 -Because 'a suite with no scenario compares nothing'
        $providers = [string[]]@(Get-ChildItem -LiteralPath $script:ProviderDir -Filter '*-good.ps1' -File | ForEach-Object { $_.BaseName -replace '-good\z', '' })
        $providers.Count | Should -BeGreaterThan 0 -Because 'the suite runs its good providers, each against the fixture directory of its name'
        $compared = Compare-NameSet -Expected $providers -Actual $names
        ($compared.Missing.Count + $compared.Extra.Count) | Should -Be 0 -Because "providers without a scenario directory: [$($compared.Missing -join ', ')]; scenario directories without a provider: [$($compared.Extra -join ', ')]"
    }

    It 'are the ones that this file compares: every fixture directory is a row of the tests below' -ForEach @(@{ Row = [string[]]@($script:ScenarioCase | ForEach-Object { $_.Scenario }) }) {
        $names = [string[]]@(Get-ChildItem -LiteralPath $script:FixtureRoot -Directory | ForEach-Object { $_.Name })
        $compared = Compare-NameSet -Expected $names -Actual $Row
        ($compared.Missing.Count + $compared.Extra.Count) | Should -Be 0 -Because "directories that no test compares: [$($compared.Missing -join ', ')]; rows without a directory: [$($compared.Extra -join ', ')]"
        $names.Count | Should -BeGreaterThan 0
    }
}

Describe 'the hand-built context of the provider suite and New-StageContext, scenario by scenario' {

    Context 'the scenario <Scenario>' -ForEach $script:ScenarioCase {

        BeforeAll {
            $script:Fixture = Import-SuiteFixture -FixtureDir $Directory
            $script:Case = $null
            if ($script:Fixture.Problems.Count -eq 0) { $script:Case = Get-ContextCase -Fixture $script:Fixture -ReadIntegersAsInt }
        }

        It 'is read by the reader of the suite without a problem' {
            $script:Fixture.Problems.Count | Should -Be 0 -Because "the fixture says: $($script:Fixture.Problems -join '; ')"
        }

        It 'has an extension that the constructor accepts: a key or a value that it refuses fails this test and names the key' {
            $script:Case | Should -Not -BeNullOrEmpty
            Assert-ExtensionAccepted -Case $script:Case -Name $Scenario
        }

        It 'has a hand-built context with the members of the stage context, in the order that stage-surface.json gives them (Stage after DeadlineUtc)' {
            $members = [string[]]@($script:Surface.vocabularies.stageContext.members)
            $members.Count | Should -BeGreaterThan 0
            $names = [string[]]@($script:Case.Hand.PSObject.Properties | ForEach-Object { $_.Name })
            $compared = Compare-NameSet -Expected $members -Actual $names
            ($compared.Missing.Count + $compared.Extra.Count) | Should -Be 0 -Because "members that the hand-built context lacks: [$($compared.Missing -join ', ')]; members that it has too many: [$($compared.Extra -join ', ')]"
            ($names -join '|') | Should -BeExactly ($members -join '|') -Because 'the members stand in the order of the stage context, which StageOrchestrator.Tests.ps1 pins for the constructor'
            if ($null -ne $script:Case.Built.Context) {
                ($script:Case.Built.Context.PSObject.Properties.Name -join '|') | Should -BeExactly ($members -join '|') -Because 'the constructor lists the members of the stage context in the same order'
            }
        }

        It 'has a hand-built Extension with the restore keys of stage-surface.json: their order, the default of each key that the scenario does not set, and the value and the type of each key that it sets' {
            $extension = $script:Case.Hand.Extension
            $keys = @($script:Surface.extensionKeys | Where-Object { [string]::Equals([string]$_.stage, 'restore', [System.StringComparison]::Ordinal) })
            $keys.Count | Should -BeGreaterThan 0
            ($extension.PSObject.Properties.Name -join '|') | Should -BeExactly (($keys | ForEach-Object { [string]$_.name }) -join '|') -Because 'the Extension of the restore stage lists its keys in the order of the surface'
            $set = Get-SuiteMember -InputObject $script:Fixture.Scenario.context -Name 'extension'
            foreach ($key in $keys) {
                $name = [string]$key.name
                $actual = $extension.PSObject.Properties[$name].Value
                $held = $(if ($set -is [pscustomobject]) { $set.PSObject.Properties[$name] } else { $null })
                $surfaceType = $(if ([string]::Equals([string]$key.type, 'int', [System.StringComparison]::Ordinal)) { 'System.Int32' } else { 'System.String' })
                if ($null -eq $held) { (Get-ValueText -Value $actual) | Should -BeExactly (Get-ValueText -Value $key.default) -Because "the scenario does not set $name, so the hand-built context holds the default of the surface" }
                else { (Get-ValueText -Value $actual) | Should -BeExactly (Get-ValueText -Value $held.Value) -Because "the scenario sets $name, so the hand-built context holds that value" }
                (Get-ValueTypeName -Value $actual) | Should -BeExactly $surfaceType -Because "the surface gives $name the type $($key.type), so a number of the fixture is an [int] in the context and not the [long] that ConvertFrom-Json reads"
            }
        }

        It 'agrees with New-StageContext member by member, in the names, the order, the types and the values, but for the differences of the table' {
            $script:Case.Built.Context | Should -Not -BeNullOrEmpty -Because "the constructor refused the extension even with its integers read as [int]: $($script:Case.Built.Refusal)"
            $left = @($script:Case.Unallowed)
            $left.Count | Should -Be 0 -Because ('the two contexts differ in what no allowed difference names: ' + (($left | ForEach-Object { Format-ContextDifference -Difference $_ }) -join '; '))
        }

        It 'shows every difference of the table: no allowed difference is stale' {
            $script:Case.Built.Context | Should -Not -BeNullOrEmpty
            foreach ($row in $script:Case.Allowed) {
                $shown = @($script:Case.Difference | Where-Object { [string]::Equals($_.Path, $row.Path, [System.StringComparison]::Ordinal) -and [string]::Equals($_.Aspect, $row.Aspect, [System.StringComparison]::Ordinal) -and [string]::Equals($_.Hand, $row.Hand, [System.StringComparison]::Ordinal) -and [string]::Equals($_.Built, $row.Built, [System.StringComparison]::Ordinal) })
                $shown.Count | Should -Be 1 -Because "the table allows $($row.Path) [$($row.Aspect)] to be $($row.Hand) in the hand-built context and $($row.Built) in the constructor's; the scenario does not show it"
            }
        }
    }
}

Describe 'the table of allowed differences' {

    It 'gives a reason for every row, and the reasons say why the difference is allowed' {
        $rows = @(Get-AllowedDifference -SubscriptionId '00000000-0000-0000-0000-000000000003' -TwinRg 'rg-twin')
        $rows.Count | Should -BeGreaterThan 0
        foreach ($row in $rows) {
            $row.Reason.Length | Should -BeGreaterThan 40 -Because "the row $($row.Path) needs a reason that can be checked"
            $row.Reason | Should -Match '^The suite never imports\b' -Because "the reason of $($row.Path) says what the suite never imports, which is why the difference is allowed"
        }
    }

    It 'holds nothing but Twin.VnetId: the suite cannot resolve the twin network, and every other member must agree' {
        $rows = @(Get-AllowedDifference -SubscriptionId '00000000-0000-0000-0000-000000000003' -TwinRg 'rg-twin')
        ($rows | ForEach-Object { "$($_.Path) [$($_.Aspect)]" }) -join '; ' | Should -BeExactly 'Twin.VnetId [value]'
    }
}

Describe 'the comparison of two contexts' {

    BeforeAll {
        # Neither the scenario nor the extension comes from the suite, so that a fault in a fixture does not take the check of the comparison down with it.
        $script:BaseContext = (Get-ConstructorOutcome -Fixture (New-SyntheticFixture -Base $script:LiteralFixture -Extension @{ TtlMinutes = [int]60 })).Context
    }

    It 'has a constructed context to start from' {
        $script:BaseContext | Should -Not -BeNullOrEmpty
    }

    It 'finds <Aspect> at <Path> in <Name>, and nothing else' -ForEach $script:ComparerCase {
        $changed = Edit-ContextCopy -Context $script:BaseContext -Change $Change
        $found = @(Get-ContextDifference -Hand $changed -Built $script:BaseContext)
        if ($Aspect -ceq 'none') { $found.Count | Should -Be 0 -Because 'a copy that is equal has no difference' }
        else {
            $found.Count | Should -Be 1 -Because ('the one change is found once, and no other difference is made up: ' + (($found | ForEach-Object { Format-ContextDifference -Difference $_ }) -join '; '))
            $found[0].Aspect | Should -BeExactly $Aspect
            $found[0].Path | Should -BeExactly $(if ($Path -ceq 'none') { '' } else { $Path })
        }
    }

    It 'names the member that moved when two members of a context swap places' {
        $changed = Edit-ContextCopy -Context $script:BaseContext -Change 'move-stage'
        $found = @(Get-ContextDifference -Hand $changed -Built $script:BaseContext)
        $found[0].Hand | Should -Match '^Stage,RunId,' -Because 'the hand-built side lists Stage first'
        $found[0].Built | Should -Match ',DeadlineUtc,Stage,Manifest,' -Because 'the constructor lists Stage after DeadlineUtc'
    }
}

Describe 'the refusal rule, in the constructor and in this file' {

    It 'refuses <Name>, names the key <Key>, and the check of this file fails naming it too' -ForEach $script:RefusalCase {
        $fixture = New-SyntheticFixture -Base $script:LiteralFixture -Extension $Extension
        $case = Get-ContextCase -Fixture $fixture
        $case.Built.Refusal.Length | Should -BeGreaterThan 0 -Because "New-StageContext must refuse $Name"
        $case.Built.Refusal | Should -Match ([regex]::Escape("'$Key'")) -Because 'the refusal names the key'
        { Assert-ExtensionAccepted -Case $case -Name 'literal' } | Should -Throw -ExpectedMessage "*'$Key'*"
        { New-SuiteContext -Fixture $fixture } | Should -Not -Throw -Because 'the suite only checks that the extension is an object, which is why this file exists'
    }

    It 'accepts <Name>, and the Extension of the hand-built context equals the constructor''s: the keys, their order, the types and the values' -ForEach $script:AcceptedCase {
        $fixture = New-SyntheticFixture -Base $script:LiteralFixture -Extension $Extension
        $case = Get-ContextCase -Fixture $fixture
        $case.Built.Refusal | Should -BeExactly '' -Because "New-StageContext must accept $Name"
        $found = @(Get-ContextDifference -Hand $case.Hand.Extension -Built $case.Built.Context.Extension)
        $found.Count | Should -Be 0 -Because ('the Extension of the two contexts differs in: ' + (($found | ForEach-Object { Format-ContextDifference -Difference $_ }) -join '; '))
    }

    It 'carries an integral number that fits an [int] as an [int] in the hand-built context, as the constructor stores it, and keeps one that does not fit as the [long] that it is' {
        $case = Get-ContextCase -Fixture (New-SyntheticFixture -Base $script:LiteralFixture -Extension @{ TtlMinutes = [long]60 }) -ReadIntegersAsInt
        $case.Built.Refusal | Should -BeExactly '' -Because 'the constructor accepts 60 as an [int]'
        (Get-ValueTypeName -Value $case.Hand.Extension.TtlMinutes) | Should -BeExactly 'System.Int32' -Because 'a [long] that fits an [int] is carried as one'
        $case.Hand.Extension.TtlMinutes | Should -Be 60
        $found = @(Get-ContextDifference -Hand $case.Hand.Extension -Built $case.Built.Context.Extension)
        $found.Count | Should -Be 0 -Because ('the Extension that the hand-built context carries is the one that the constructor stores: ' + (($found | ForEach-Object { Format-ContextDifference -Difference $_ }) -join '; '))
        $large = New-SuiteContext -Fixture (New-SyntheticFixture -Base $script:LiteralFixture -Extension @{ TtlMinutes = [long]2147483648 })
        (Get-ValueTypeName -Value $large.Extension.TtlMinutes) | Should -BeExactly 'System.Int64' -Because 'a number that does not fit an [int] cannot be carried as one, so it stays as it is and the constructor refuses it'
        $large.Extension.TtlMinutes | Should -Be 2147483648
    }

    It 'carries <Name> as <Type> in the hand-built context, and the constructor refuses it naming the key' -ForEach $script:IntegerEdgeCase {
        $fixture = New-SyntheticFixture -Base $script:LiteralFixture -Extension @{ TtlMinutes = $Number }
        $hand = New-SuiteContext -Fixture $fixture
        (Get-ValueTypeName -Value $hand.Extension.TtlMinutes) | Should -BeExactly $Type -Because 'a number that fits an [int] is carried as an [int] and one that does not fit stays a [long]; the constructor refuses all four numbers of this test (they are outside 30 to 1440) with the same message whatever their type, so the type that the hand-built context carries is the only place where the edge of the [int] range shows'
        $hand.Extension.TtlMinutes | Should -Be $Number -Because 'the number is carried as it is, in the type that it fits'
        $built = Get-ConstructorOutcome -Fixture $fixture -ReadIntegersAsInt
        $built.Refusal | Should -Match ([regex]::Escape("'TtlMinutes'")) -Because 'the constructor refuses the number and names the key'
    }

    It 'is given no artifacts folder by the suite, which the constructor refuses: both contexts are compared with the same folder' {
        $default = New-SuiteContext -Fixture $script:LiteralFixture
        $default.ArtifactsDir | Should -BeExactly '' -Because 'the suite builds its contexts without an artifacts folder'
        $source = $script:LiteralFixture.Scenario.context
        { New-StageContext -Stage restore -RunId ([string]$source.runId) -SubscriptionId ([string]$source.subscriptionId) -Region ([string]$source.region) -SourceCellRg ([string]$source.sourceCellRg) -TwinRg ([string]$source.twinRg) -CellType validation-twin -ArtifactsDir '' } | Should -Throw -ExpectedMessage '*ArtifactsDir*'
    }
}
