#Requires -Version 7.4

# the schema of the measured-recovery object, the fixtures that stand for it, and the planted documents that it must refuse.
# The expected files under tests/scoring/fixtures/measured were derived by hand from the clock rules and the target rules and never from the function.

BeforeDiscovery {
    $script:FixtureCase = @('all-measured', 'platform-fallbacks', 'lower-bound-missed', 'precedence', 'rpo-sources', 'estimates', 'negative-span', 'no-results', 'no-targets', 'workloads')

    # Each row plants one defect in a document that is valid: Base names the expected fixture, Set puts a value at a dotted path (a number indexes a list)
    # and Remove deletes a member. Every row has to be refused, and each unmodified Base has to be accepted (the control of the Describe below).
    $script:InvalidDocument = @(
        @{ Title = 'an empty object'; Base = 'all-measured'; Remove = @('schemaVersion', 't0', 'clocks', 'comparison', 'drill') }
        @{ Title = 'no schemaVersion'; Base = 'all-measured'; Remove = @('schemaVersion') }
        @{ Title = 'schemaVersion 2.0'; Base = 'all-measured'; Set = @{ 'schemaVersion' = '2.0' } }
        @{ Title = 'schemaVersion as a number'; Base = 'all-measured'; Set = @{ 'schemaVersion' = 1 } }
        @{ Title = 'an extra member at the root'; Base = 'all-measured'; Set = @{ 'score' = 1 } }
        @{ Title = 'no t0'; Base = 'all-measured'; Remove = @('t0') }
        @{ Title = 'no clocks'; Base = 'all-measured'; Remove = @('clocks') }
        @{ Title = 'no comparison'; Base = 'all-measured'; Remove = @('comparison') }
        @{ Title = 'no drill'; Base = 'all-measured'; Remove = @('drill') }
        @{ Title = 'a run id with a capital letter'; Base = 'all-measured'; Set = @{ 'runId' = 'DR-1' } }
        @{ Title = 'a run id of 41 characters'; Base = 'all-measured'; Set = @{ 'runId' = ('a' * 41) } }
        @{ Title = 'a run id that ends in a line feed'; Base = 'all-measured'; Set = @{ 'runId' = "dr-1`n" } }
        @{ Title = 't0 with a space for the T'; Base = 'all-measured'; Set = @{ 't0' = '2026-10-22 10:00:00Z' } }
        @{ Title = 't0 with an offset'; Base = 'all-measured'; Set = @{ 't0' = '2026-10-22T10:00:00+00:00' } }
        @{ Title = 't0 with no zone'; Base = 'all-measured'; Set = @{ 't0' = '2026-10-22T10:00:00' } }
        @{ Title = 't0 with a lower case z'; Base = 'all-measured'; Set = @{ 't0' = '2026-10-22T10:00:00z' } }
        @{ Title = 't0 with a fraction that ends in 0'; Base = 'all-measured'; Set = @{ 't0' = '2026-10-22T10:00:00.50Z' } }
        @{ Title = 't0 with a dot and no digit'; Base = 'all-measured'; Set = @{ 't0' = '2026-10-22T10:00:00.Z' } }
        @{ Title = 't0 with eight fractional digits'; Base = 'all-measured'; Set = @{ 't0' = '2026-10-22T10:00:00.12345678Z' } }
        @{ Title = 't0 that ends in a line feed'; Base = 'all-measured'; Set = @{ 't0' = "2026-10-22T10:00:00Z`n" } }
        @{ Title = 't0 as a number'; Base = 'all-measured'; Set = @{ 't0' = 5 } }
        @{ Title = 'no rtoApp clock'; Base = 'all-measured'; Remove = @('clocks.rtoApp') }
        @{ Title = 'a fourth clock'; Base = 'all-measured'; Set = @{ 'clocks.rtoExtra' = @{ valueSeconds = 1; source = 'platform'; confidence = 'high'; bound = 'exact' } } }
        @{ Title = 'an extra member in a clock'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.target' = 1 } }
        @{ Title = 'a clock value as text'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.valueSeconds' = '1500' } }
        @{ Title = 'a negative clock value'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.valueSeconds' = -1 } }
        @{ Title = 'a clock source that is no source'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.source' = 'robot' } }
        @{ Title = 'a clock source in capitals'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.source' = 'Platform' } }
        @{ Title = 'a clock confidence that is no confidence'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.confidence' = 'certain' } }
        @{ Title = 'a clock bound that is no bound'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.bound' = 'upper-bound' } }
        @{ Title = 'a clock with a value and the source none'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.source' = 'none' } }
        @{ Title = 'a clock with a value and the confidence none'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.confidence' = 'none' } }
        @{ Title = 'a clock with a value and the bound none'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.bound' = 'none' } }
        @{ Title = 'a clock with a value and a reason'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.reason' = 'not-measured' } }
        @{ Title = 'a clock with no value and no reason'; Base = 'platform-fallbacks'; Remove = @('clocks.rtoApp.reason') }
        @{ Title = 'a clock with no value and a source'; Base = 'platform-fallbacks'; Set = @{ 'clocks.rtoApp.source' = 'platform' } }
        @{ Title = 'a clock with no value and a confidence'; Base = 'platform-fallbacks'; Set = @{ 'clocks.rtoApp.confidence' = 'low' } }
        @{ Title = 'a clock with no value and a bound'; Base = 'platform-fallbacks'; Set = @{ 'clocks.rtoApp.bound' = 'exact' } }
        @{ Title = 'a clock reason that is no clock reason'; Base = 'platform-fallbacks'; Set = @{ 'clocks.rtoApp.reason' = 'estimate' } }
        @{ Title = 'a clock instant with an offset'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.startedAt' = '2026-10-22T10:00:00+00:00' } }
        @{ Title = 'a clock instant as a number'; Base = 'all-measured'; Set = @{ 'clocks.rtoData.endedAt' = 5 } }
        @{ Title = 'a row with no workload'; Base = 'all-measured'; Remove = @('comparison.0.workload') }
        @{ Title = 'a row with no targetSeconds'; Base = 'all-measured'; Remove = @('comparison.0.targetSeconds') }
        @{ Title = 'a row with no valueSeconds'; Base = 'all-measured'; Remove = @('comparison.0.valueSeconds') }
        @{ Title = 'an extra member in a row'; Base = 'all-measured'; Set = @{ 'comparison.0.margin' = 1 } }
        @{ Title = 'a metric that is no metric'; Base = 'all-measured'; Set = @{ 'comparison.0.metric' = 'rtt' } }
        @{ Title = 'a basis that is no basis'; Base = 'all-measured'; Set = @{ 'comparison.1.basis' = 'rto' } }
        @{ Title = 'the metric rto with the basis rpo'; Base = 'all-measured'; Set = @{ 'comparison.1.basis' = 'rpo' } }
        @{ Title = 'the metric rpo with the basis rto-app'; Base = 'all-measured'; Set = @{ 'comparison.0.basis' = 'rto-app' } }
        @{ Title = 'a verdict that is no verdict'; Base = 'all-measured'; Set = @{ 'comparison.0.verdict' = 'maybe' } }
        @{ Title = 'a verdict in capitals'; Base = 'all-measured'; Set = @{ 'comparison.0.verdict' = 'Met' } }
        @{ Title = 'a reason on a met row'; Base = 'all-measured'; Set = @{ 'comparison.0.reason' = 'estimate' } }
        @{ Title = 'a reason on a missed row'; Base = 'lower-bound-missed'; Set = @{ 'comparison.1.reason' = 'lower-bound' } }
        @{ Title = 'an unknown row with no reason'; Base = 'platform-fallbacks'; Remove = @('comparison.1.reason') }
        @{ Title = 'a reason that is no reason'; Base = 'platform-fallbacks'; Set = @{ 'comparison.1.reason' = 'because' } }
        @{ Title = 'a met row with no value'; Base = 'all-measured'; Set = @{ 'comparison.0.valueSeconds' = $null } }
        @{ Title = 'a met row with no target'; Base = 'all-measured'; Set = @{ 'comparison.0.targetSeconds' = $null } }
        @{ Title = 'a missed row with no value'; Base = 'lower-bound-missed'; Set = @{ 'comparison.1.valueSeconds' = $null } }
        @{ Title = 'a met row with no value and the source, confidence and bound none (only the rule that met needs a number refuses it)'; Base = 'all-measured'; Set = @{ 'comparison.0.valueSeconds' = $null; 'comparison.0.source' = 'none'; 'comparison.0.confidence' = 'none'; 'comparison.0.bound' = 'none' } }
        @{ Title = 'a missed row with no value and the source, confidence and bound none'; Base = 'lower-bound-missed'; Set = @{ 'comparison.1.valueSeconds' = $null; 'comparison.1.source' = 'none'; 'comparison.1.confidence' = 'none'; 'comparison.1.bound' = 'none' } }
        @{ Title = 'a negative value in a row'; Base = 'all-measured'; Set = @{ 'comparison.0.valueSeconds' = -1 } }
        @{ Title = 'a row with no target that is not no-target'; Base = 'no-targets'; Set = @{ 'drill.rto.reason' = 'estimate' } }
        @{ Title = 'a row with no target that is met'; Base = 'no-targets'; Set = @{ 'drill.rto.verdict' = 'met' } }
        @{ Title = 'the reason no-target on a row that has a target'; Base = 'platform-fallbacks'; Set = @{ 'comparison.1.reason' = 'no-target' } }
        @{ Title = 'a row with no value and a source'; Base = 'no-results'; Set = @{ 'comparison.0.source' = 'platform' } }
        @{ Title = 'a row with no value and a confidence'; Base = 'no-results'; Set = @{ 'comparison.0.confidence' = 'high' } }
        @{ Title = 'a row with no value and a bound'; Base = 'no-results'; Set = @{ 'comparison.0.bound' = 'exact' } }
        @{ Title = 'a row with a value and the source none'; Base = 'all-measured'; Set = @{ 'comparison.0.source' = 'none' } }
        @{ Title = 'a row with a value and the confidence none'; Base = 'all-measured'; Set = @{ 'comparison.0.confidence' = 'none' } }
        @{ Title = 'a row with a value and the bound none'; Base = 'all-measured'; Set = @{ 'comparison.0.bound' = 'none' } }
        @{ Title = 'a negative target'; Base = 'all-measured'; Set = @{ 'comparison.0.targetSeconds' = -1 } }
        @{ Title = 'a target as text'; Base = 'all-measured'; Set = @{ 'comparison.0.targetSeconds' = '3600' } }
        @{ Title = 'a workload label with a slash'; Base = 'all-measured'; Set = @{ 'comparison.0.workload' = 'rg/vm' } }
        @{ Title = 'an empty workload label'; Base = 'all-measured'; Set = @{ 'comparison.0.workload' = '' } }
        @{ Title = 'a workload label of 129 characters'; Base = 'all-measured'; Set = @{ 'comparison.0.workload' = ('w' * 129) } }
        @{ Title = 'a workload label as a number'; Base = 'all-measured'; Set = @{ 'comparison.0.workload' = 5 } }
        @{ Title = 'a comparison that is not a list'; Base = 'all-measured'; Set = @{ 'comparison' = @{ workload = 'drill' } } }
        @{ Title = 'no rpo in drill'; Base = 'all-measured'; Remove = @('drill.rpo') }
        @{ Title = 'an extra member in drill'; Base = 'all-measured'; Set = @{ 'drill.worst' = $null } }
        @{ Title = 'drill.rto as text'; Base = 'all-measured'; Set = @{ 'drill.rto' = 'met' } }
        @{ Title = 'drill.rto with the metric rpo'; Base = 'all-measured'; Set = @{ 'drill.rto.metric' = 'rpo'; 'drill.rto.basis' = 'rpo' } }
        @{ Title = 'drill.rpo with the metric rto'; Base = 'all-measured'; Set = @{ 'drill.rpo.metric' = 'rto'; 'drill.rpo.basis' = 'rto-app' } }
        @{ Title = 'an extra member in a drill row'; Base = 'all-measured'; Set = @{ 'drill.rto.margin' = 1 } }
    )
    foreach ($row in $script:InvalidDocument) {
        if (-not $row.ContainsKey('Set')) { $row['Set'] = @{} }
        if (-not $row.ContainsKey('Remove')) { $row['Remove'] = @() }
    }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'MeasuredRecoveryTestSupport.ps1')
    $script:Import = Import-MeasuredModule
    $script:SchemaPath = Join-Path (Get-MeasuredRepoRoot) 'src' 'scripts' 'dr-pipeline' 'schema' 'measured-recovery-metrics.schema.json'
    $script:SchemaText = Get-MeasuredSchemaText
    $script:Schema = Read-MeasuredJsonText -Text $script:SchemaText
    $script:ResultSchemaText = Get-StageResultSchemaText

    # Every value of a tree that satisfies a test, with its path (for the rules that read the whole schema).
    function Find-SchemaNode {
        param($Node, [scriptblock]$Where, [string]$Path = '$')
        if ($Node -is [System.Collections.IDictionary]) {
            if (& $Where $Node) { [pscustomobject]@{ Path = $Path; Node = $Node } }
            foreach ($key in $Node.Keys) { Find-SchemaNode -Node $Node[$key] -Where $Where -Path "$Path.$key" }
        }
        elseif ($Node -is [System.Array]) {
            for ($index = 0; $index -lt $Node.Length; $index++) { Find-SchemaNode -Node $Node[$index] -Where $Where -Path "$Path[$index]" }
        }
    }
    function Get-ValidDocument {
        param([Parameter(Mandatory)][string]$Name)
        Read-MeasuredFixture -Name $Name -Kind expected
    }
    function Test-InstantText {
        param([string]$Text)
        $parsed = [datetimeoffset]::MinValue
        if ($Text -cnotmatch '\A(?<head>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.(?<fraction>[0-9]{1,7}))?Z\z') { return $false }
        $fraction = [string]$Matches['fraction']
        $normalized = $Matches['head'] + '.' + $(if ($fraction.Length -gt 0) { $fraction.PadRight(7, '0') } else { '0000000' }) + 'Z'
        if (-not [datetimeoffset]::TryParseExact($normalized, "yyyy-MM-dd'T'HH:mm:ss.fffffffK", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $false }
        [string]::Equals($parsed.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", [System.Globalization.CultureInfo]::InvariantCulture), $Text, [System.StringComparison]::Ordinal)
    }
}

Describe 'measured-recovery-metrics.schema.json: the contract' {
    It 'is a JSON object and declares the $id of its own path, the 2020-12 dialect and no forge.azure.com or forge.microsoft.com host' {
        $root = Get-MeasuredRepoRoot
        $relative = [System.IO.Path]::GetRelativePath($root, $script:SchemaPath).Replace('\', '/')
        $relative | Should -BeExactly 'src/scripts/dr-pipeline/schema/measured-recovery-metrics.schema.json'
        $script:Schema['$id'] | Should -BeExactly ('https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/' + $relative)
        $script:Schema['$schema'] | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
        $script:SchemaText | Should -Not -Match 'forge\.azure\.com|forge\.microsoft\.com'
    }

    It 'has the schemaVersion 1.0 and the six members of the object, and nothing else' {
        $script:Schema['properties']['schemaVersion']['const'] | Should -BeExactly '1.0'
        (@($script:Schema['properties'].Keys) -join ',') | Should -BeExactly 'schemaVersion,runId,t0,clocks,comparison,drill'
        (@($script:Schema['required']) -join ',') | Should -BeExactly 'schemaVersion,t0,clocks,comparison,drill'
    }

    It 'is read and not silently ignored: it refuses an empty object, and a schema that cannot be parsed accepts every document (the reason for that check)' {
        Test-MeasuredDocument -Json '{}' -SchemaText $script:SchemaText | Should -BeFalse
        Test-MeasuredDocument -Json '{}' -SchemaText '{' | Should -BeTrue
    }

    It 'closes every object: each schema of type object says additionalProperties false' {
        $objects = @(Find-SchemaNode -Node $script:Schema -Where { param($node) $node.Contains('type') -and $node['type'] -is [string] -and $node['type'] -ceq 'object' })
        $objects.Count | Should -BeGreaterOrEqual 5 -Because 'the root, clocks, drill, a clock and a row are objects'
        $open = @($objects | Where-Object { -not $_.Node.Contains('additionalProperties') -or $_.Node['additionalProperties'] -ne $false })
        (@($open | ForEach-Object { $_.Path }) -join '; ') | Should -BeExactly ''
    }

    It 'anchors every pattern with ^ and \z and uses neither \s, \S, \d, \D, \w nor \W (Test-Json and .NET read them differently)' {
        $patterns = @(Find-SchemaNode -Node $script:Schema -Where { param($node) $node.Contains('pattern') } | ForEach-Object { [string]$_.Node['pattern'] })
        $patterns.Count | Should -BeGreaterOrEqual 3 -Because 'the run id, an instant and the workload carry a pattern'
        foreach ($pattern in $patterns) {
            $pattern.StartsWith('^', [System.StringComparison]::Ordinal) | Should -BeTrue
            $pattern.EndsWith('\z', [System.StringComparison]::Ordinal) | Should -BeTrue
            $pattern | Should -Not -Match '\\[sSdDwW]'
        }
    }

    It 'lists the closed vocabularies, in the order of the schema' {
        $defs = $script:Schema['$defs']
        (@($defs['clock']['properties']['source']['enum']) -join ',') | Should -BeExactly 'platform,in-guest,forge-timer,estimate,none'
        (@($defs['clock']['properties']['confidence']['enum']) -join ',') | Should -BeExactly 'high,medium,low,none'
        (@($defs['clock']['properties']['bound']['enum']) -join ',') | Should -BeExactly 'exact,lower-bound,none'
        (@($defs['clock']['properties']['reason']['enum']) -join ',') | Should -BeExactly 'not-measured,clock-order'
        (@($defs['row']['properties']['metric']['enum']) -join ',') | Should -BeExactly 'rto,rpo'
        (@($defs['row']['properties']['basis']['enum']) -join ',') | Should -BeExactly 'rto-app,rto-data,rpo'
        (@($defs['row']['properties']['verdict']['enum']) -join ',') | Should -BeExactly 'met,missed,unknown'
        (@($defs['row']['properties']['reason']['enum']) -join ',') | Should -BeExactly 'not-measured,no-target,estimate,lower-bound,clock-order,invalid-target'
        (@($defs['row']['properties']['source']['enum']) -join ',') | Should -BeExactly 'platform,in-guest,forge-timer,estimate,none'
        (@($defs['row']['properties']['confidence']['enum']) -join ',') | Should -BeExactly 'high,medium,low,none'
        (@($defs['row']['properties']['bound']['enum']) -join ',') | Should -BeExactly 'exact,lower-bound,none'
    }

    It 'accepts a document that carries the optional run id' {
        $document = Get-ValidDocument -Name 'all-measured'
        [void](Edit-MeasuredTree -Tree $document -Set @{ 'runId' = 'dr-20261022-0a1b2c3d' })
        Test-MeasuredDocument -Json (ConvertTo-Json -InputObject $document -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue
    }
}

Describe 'the fixtures of the measured-recovery object: <_>' -ForEach $script:FixtureCase {
    BeforeAll {
        $script:CaseName = $_
    }

    It 'has inputs that are valid stage-module results (stage-module-result.schema.json), at the drill level and in each workload' {
        $caseInput = Read-MeasuredFixture -Name $script:CaseName -Kind input
        $results = [System.Collections.Generic.List[object]]::new()
        foreach ($result in @($caseInput['results'])) { $results.Add($result) }
        if ($caseInput.Contains('workloads')) { foreach ($workload in @($caseInput['workloads'])) { foreach ($result in @($workload['results'])) { $results.Add($result) } } }
        foreach ($result in $results) {
            Test-MeasuredDocument -Json (ConvertTo-Json -InputObject $result -Depth 30 -Compress) -SchemaText $script:ResultSchemaText | Should -BeTrue
        }
    }

    It 'has an expected object that is valid against the schema' {
        $json = [System.IO.File]::ReadAllText((Get-MeasuredFixturePath -Name $script:CaseName -Kind expected))
        Test-MeasuredDocument -Json $json -SchemaText $script:SchemaText | Should -BeTrue
    }

    It 'writes every instant of the expected object in the form that the module writes, and each one is a real date and time' {
        $expected = Read-MeasuredFixture -Name $script:CaseName -Kind expected
        $instants = @(Find-SchemaNode -Node $expected -Where { param($node) $node.Contains('startedAt') -or $node.Contains('endedAt') } | ForEach-Object {
                if ($_.Node.Contains('startedAt')) { $_.Node['startedAt'] }
                if ($_.Node.Contains('endedAt')) { $_.Node['endedAt'] }
            })
        if ($expected['t0'] -is [string]) { $instants += $expected['t0'] }
        foreach ($instant in $instants) { Test-InstantText -Text $instant | Should -BeTrue }
    }

    It 'holds no GUID, host name, address or resource id' {
        $texts = @(
            [System.IO.File]::ReadAllText((Get-MeasuredFixturePath -Name $script:CaseName -Kind input))
            [System.IO.File]::ReadAllText((Get-MeasuredFixturePath -Name $script:CaseName -Kind expected))
        )
        foreach ($text in $texts) {
            $text | Should -Not -Match '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
            $text | Should -Not -Match '(?i)windows\.net|azure\.com|microsoft\.com|azmk8s\.io'
            $text | Should -Not -Match '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}'
            $text | Should -Not -Match '(?i)/subscriptions/|resourceGroups'
        }
    }
}

Describe 'documents that the schema must refuse' {
    It 'accepts the unmodified document <_> (the control of every row below)' -ForEach @('all-measured', 'platform-fallbacks', 'lower-bound-missed', 'no-results', 'no-targets', 'negative-span') {
        Test-MeasuredDocument -Json (ConvertTo-Json -InputObject (Get-ValidDocument -Name $_) -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue
    }

    It 'accepts a workload label of one character, one of 128 characters and one with a space and a non-ASCII letter: the bounds of the schema are inclusive' {
        foreach ($label in @('w', ('w' * 128), ('web tier ' + [char]0x00E9))) {
            $document = Get-ValidDocument -Name 'all-measured'
            [void](Edit-MeasuredTree -Tree $document -Set @{ 'comparison.0.workload' = $label })
            Test-MeasuredDocument -Json (ConvertTo-Json -InputObject $document -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue -Because "a label of $($label.Length) characters"
        }
    }

    It 'accepts a run id of one character and one of 40 characters, the bounds of the schema (the caller adds the run id; the module never does)' {
        foreach ($runId in @('r', ('r' + ('0' * 39)))) {
            $document = Get-ValidDocument -Name 'all-measured'
            [void](Edit-MeasuredTree -Tree $document -Set @{ 'runId' = $runId })
            Test-MeasuredDocument -Json (ConvertTo-Json -InputObject $document -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue -Because "a run id of $($runId.Length) characters"
        }
    }

    It 'refuses <Title>' -ForEach $script:InvalidDocument {
        $document = Get-ValidDocument -Name $Base
        [void](Edit-MeasuredTree -Tree $document -Set $Set -Remove $Remove)
        Test-MeasuredDocument -Json (ConvertTo-Json -InputObject $document -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeFalse
    }
}

Describe 'Get-MeasuredRecovery over the fixture <_>' -ForEach $script:FixtureCase {
    BeforeAll {
        $script:GoldenName = $_

        # The arguments of one case, read from a tree of either kind: an ordered dictionary (the instants are text) or what ConvertFrom-Json gives.
        function Get-CaseMember {
            param($Case, [string]$Name)
            if ($Case -is [System.Collections.IDictionary]) { if ($Case.Contains($Name)) { return , $Case[$Name] } }
            elseif ($null -ne $Case.PSObject.Properties[$Name]) { return , $Case.PSObject.Properties[$Name].Value }
            $null
        }
        function Get-CaseArgument {
            param($Case)
            $arguments = @{ Results = (Get-CaseMember -Case $Case -Name 'results'); Targets = (Get-CaseMember -Case $Case -Name 'targets') }
            foreach ($pair in @(@('Estimates', 'estimates'), @('Workloads', 'workloads'))) {
                $member = Get-CaseMember -Case $Case -Name $pair[1]
                if ($null -ne $member) { $arguments[$pair[0]] = $member }
            }
            $arguments
        }
        function Invoke-ReverseList {
            # A copy of an ordered-dictionary tree in which every list is reversed (the order of the input must never matter).
            param($Node)
            if ($Node -is [System.Collections.IDictionary]) {
                $copy = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
                foreach ($key in $Node.Keys) { $copy[$key] = Invoke-ReverseList -Node $Node[$key] }
                return $copy
            }
            if ($Node -is [System.Array]) {
                $items = [System.Collections.Generic.List[object]]::new()
                for ($index = $Node.Length - 1; $index -ge 0; $index--) { $items.Add((Invoke-ReverseList -Node $Node[$index])) }
                return , $items.ToArray()
            }
            $Node
        }
    }

    It 'gives the expected object when the instants are text' {
        $arguments = Get-CaseArgument -Case (Read-MeasuredFixture -Name $script:GoldenName -Kind input)
        $actual = ConvertTo-MeasuredTree -InputObject (Get-MeasuredRecovery @arguments)
        @(Compare-MeasuredTree -Expected (Read-MeasuredFixture -Name $script:GoldenName -Kind expected) -Actual $actual) | Should -BeNullOrEmpty
    }

    It 'gives the same object when the instants are the [datetime] that ConvertFrom-Json makes (objects, not dictionaries)' {
        $arguments = Get-CaseArgument -Case (Read-MeasuredFixture -Name $script:GoldenName -Kind input -As json)
        $actual = ConvertTo-MeasuredTree -InputObject (Get-MeasuredRecovery @arguments)
        @(Compare-MeasuredTree -Expected (Read-MeasuredFixture -Name $script:GoldenName -Kind expected) -Actual $actual) | Should -BeNullOrEmpty
    }

    It 'gives an object that validates against the schema' {
        $arguments = Get-CaseArgument -Case (Read-MeasuredFixture -Name $script:GoldenName -Kind input)
        Test-MeasuredDocument -Json (ConvertTo-Json -InputObject (Get-MeasuredRecovery @arguments) -Depth 30 -Compress) -SchemaText $script:SchemaText | Should -BeTrue
    }

    It 'gives the same object when every list of the input is in the opposite order' {
        $arguments = Get-CaseArgument -Case (Invoke-ReverseList -Node (Read-MeasuredFixture -Name $script:GoldenName -Kind input))
        $actual = ConvertTo-MeasuredTree -InputObject (Get-MeasuredRecovery @arguments)
        @(Compare-MeasuredTree -Expected (Read-MeasuredFixture -Name $script:GoldenName -Kind expected) -Actual $actual) | Should -BeNullOrEmpty
    }

    It 'does not change its input' {
        $arguments = Get-CaseArgument -Case (Read-MeasuredFixture -Name $script:GoldenName -Kind input)
        $before = ConvertTo-Json -InputObject $arguments -Depth 30 -Compress
        [void](Get-MeasuredRecovery @arguments)
        (ConvertTo-Json -InputObject $arguments -Depth 30 -Compress) | Should -BeExactly $before
    }
}

AfterAll {
    Remove-MeasuredModule -State $script:Import
}
