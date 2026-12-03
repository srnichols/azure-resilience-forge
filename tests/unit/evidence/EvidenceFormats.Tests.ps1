#Requires -Version 7.4
#Requires -Modules Pester

# The three optional evidence formats, their vendored schemas, mutations and stage modules.

BeforeDiscovery {
    $script:ModuleCase = @(
        @{ Id = 'oscal-exporter'; Relative = 'evidence/work/oscal/assessment-results.json' }
        @{ Id = 'cloudevents-emitter'; Relative = 'evidence/work/cloudevents.ndjson' }
        @{ Id = 'otel-spans'; Relative = 'evidence/work/otel/spans.json' }
    )
    $script:CellType = @(
        @{ Name = 'validation-twin' }
        @{ Name = 'recovery-twin-ephemeral' }
        @{ Name = 'recovery-twin-persistent' }
        @{ Name = 'forensic' }
        @{ Name = 'analytics' }
    )
    $script:OtlpMutant = @(
        @{ Name = 'an uppercase traceId'; Relative = 'invalid/otel-uppercase-trace-id.json' }
        @{ Name = 'a string enum'; Relative = 'invalid/otel-string-enum.json' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:SchemaDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema'
    $script:VendoredDir = Join-Path $script:SchemaDir 'vendored'
    $script:ModuleDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score'
    $script:DescriptorDir = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'formats'
    $script:RunPath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'bundle' 'run.sample.json'
    $script:ModulePath = Join-Path $script:LibDir 'EvidenceFormats.psm1'
    $script:CommonPath = Join-Path $script:LibDir 'EvidenceCommon.psm1'
    $script:BundlePath = Join-Path $script:LibDir 'EvidenceBundle.psm1'
    $script:RuntimeModuleCase = @(
        @{ Id = 'oscal-exporter'; Relative = 'evidence/work/oscal/assessment-results.json' }
        @{ Id = 'cloudevents-emitter'; Relative = 'evidence/work/cloudevents.ndjson' }
        @{ Id = 'otel-spans'; Relative = 'evidence/work/otel/spans.json' }
    )
    $script:RuntimeCellType = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })

    Import-Module $script:CommonPath
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
    Import-Module $script:BundlePath
    if (Test-Path -LiteralPath $script:ModulePath -PathType Leaf) {
        Import-Module $script:ModulePath
    }

    $script:OscalSchemaPath = Join-Path $script:VendoredDir 'oscal_assessment-results_schema.json'
    $script:CloudEventsSchemaPath = Join-Path $script:VendoredDir 'cloudevents.json'
    $script:OtlpSchemaPath = Join-Path $script:SchemaDir 'otlp-spans-subset.schema.json'
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:Forbidden = @('az', 'az.cmd', 'az.exe', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Invoke-Expression', 'Connect-AzAccount')

    function Get-RunFixture {
        [CmdletBinding()]
        param()
        Read-EvidenceJson -Path $script:RunPath
    }

    function Get-CanonicalText {
        [CmdletBinding()]
        param([AllowNull()][object]$Value)
        ConvertTo-CanonicalJson -InputObject $Value
    }

    function Get-ObjectMember {
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Object, [Parameter(Mandatory)][string]$Name)
        if ($Object -is [System.Collections.IDictionary]) {
            if ($Object.Contains($Name)) { return , $Object[$Name] }
            return $null
        }
        $property = $Object.PSObject.Properties[$Name]
        if ($null -eq $property) { return $null }
        , $property.Value
    }

    function Get-ExpectedControlId {
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Run)
        $control = [System.Collections.Generic.List[string]]::new()
        foreach ($mapping in @($Run['Mappings'])) {
            foreach ($item in @($mapping['controls'])) {
                if ($item['id'] -is [string]) { $control.Add($item['id']) }
            }
        }
        [string[]]@($control | Sort-Object -Unique)
    }

    function Test-CloudEventDocument {
        [CmdletBinding()]
        [OutputType([bool])]
        param(
            [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
            [Parameter(Mandatory)][string]$RunId,
            [Parameter(Mandatory)][string]$Prefix
        )

        if (-not $Text.EndsWith("`n", [System.StringComparison]::Ordinal)) { return $false }
        $line = @($Text.Substring(0, $Text.Length - 1) -split "`n" -replace "`r$", '')
        if ($line.Count -ne 2 -or @($line | Where-Object { [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) { return $false }
        $expectedType = @("$Prefix.drill.completed", "$Prefix.evidence.assembled")
        for ($index = 0; $index -lt $line.Count; $index++) {
            if (-not [bool](Test-Json -Json $line[$index] -SchemaFile $script:CloudEventsSchemaPath -ErrorAction SilentlyContinue)) { return $false }
            $cloudEvent = Read-EvidenceJson -Json $line[$index]
            if ([string](Get-ObjectMember -Object $cloudEvent -Name 'specversion') -cne '1.0') { return $false }
            if ([string](Get-ObjectMember -Object $cloudEvent -Name 'source') -cne "/forge/drills/$RunId") { return $false }
            if ([string](Get-ObjectMember -Object $cloudEvent -Name 'type') -cne $expectedType[$index]) { return $false }
            $data = Get-ObjectMember -Object $cloudEvent -Name 'data'
            if ($null -eq $data) { return $false }
            $json = Get-CanonicalText -Value $data
            if ($json -match 'seal|signature|bundleSha256|bundleHash') { return $false }
        }
        $true
    }

    function Write-ByteFile {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Path,
            [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes
        )
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        [System.IO.File]::WriteAllBytes($Path, $Bytes)
    }

    function Write-JsonFile {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Path, [AllowNull()][object]$Value)
        Write-ByteFile -Path $Path -Bytes (ConvertTo-CanonicalJson -InputObject $Value -AsBytes)
    }

    function New-FormatModuleCase {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates an isolated Pester TestDrive fixture only.')]
        [CmdletBinding()]
        param()

        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $artifacts = Join-Path $directory 'artifacts'
        [void][System.IO.Directory]::CreateDirectory($artifacts)
        $run = Get-RunFixture
        $result = [object[]]@($run['Results'])
        Write-JsonFile -Path (Join-Path $artifacts 'stage-0-protect-result.json') -Value ([ordered]@{
                schemaVersion = '2.0'; runId = $run['Id']; status = 'success'; moduleResults = [object[]]@($result[3])
            })
        Write-JsonFile -Path (Join-Path $artifacts 'stage-2-result.json') -Value ([ordered]@{
                schemaVersion = '2.0'; runId = $run['Id']; status = 'success'; moduleResults = [object[]]@($result[2])
            })
        Write-JsonFile -Path (Join-Path $artifacts 'stage-4-result.json') -Value ([ordered]@{
                schemaVersion = '2.0'; runId = $run['Id']; status = 'success'; engines = [object[]]@($result[1])
            })
        Write-JsonFile -Path (Join-Path $artifacts 'stage-6-result.json') -Value ([ordered]@{
                schemaVersion = '2.0'; runId = $run['Id']; status = 'success'; moduleResults = [object[]]@($result[0])
            })
        Write-JsonFile -Path (Join-Path $artifacts 'measured-recovery.json') -Value $run['Measured']
        Write-JsonFile -Path (Join-Path $artifacts 'score-v2-result.json') -Value $run['Score']
        $work = Join-Path (Join-Path $artifacts 'evidence') 'work'
        Write-JsonFile -Path (Join-Path $work 'compliance-mapping.json') -Value $run['Mappings']
        Write-JsonFile -Path (Join-Path $work 'export-state.json') -Value $run['Export']
        $context = [pscustomobject]@{
            RunId       = $run['Id']
            CellType    = $run['CellType']
            ArtifactsDir = $artifacts
            Manifest    = [pscustomobject]@{ metadata = [pscustomobject]@{ name = $run['ManifestName'] } }
        }
        [pscustomobject]@{ Root = $directory; Artifacts = $artifacts; Work = $work; Context = $context }
    }
}

AfterAll {
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $added = @($loaded | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    if ($added.Count -gt 0) { Remove-Module -Name $added -ErrorAction SilentlyContinue }
}

Describe 'vendored schemas and Forge schema' {
    It 'records source, version, retrieval date, licence and pinned hashes for both upstream schemas' {
        $readme = Get-Content -LiteralPath (Join-Path $script:VendoredDir 'README.md') -Raw
        foreach ($token in @('OSCAL v1.2.3', 'CloudEvents specification v1.0.2', '2026-12-01', 'CC0 1.0', 'Apache License 2.0', '4034e2032332dbf597e59e0646ec16c2c31df992962490371e91f47b219ff42c', 'e28a6d252d7b7238d176618f6bbf6cde570b26a867bc5241563aed34c9dd1d83')) {
            $readme | Should -Match ([regex]::Escape($token))
        }
    }

    It 'keeps the OSCAL schema bytes and id from the official v1.2.3 release' {
        (Get-FileHash -LiteralPath $script:OscalSchemaPath -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly '4034e2032332dbf597e59e0646ec16c2c31df992962490371e91f47b219ff42c'
        $schema = Read-EvidenceJson -Path $script:OscalSchemaPath
        $schema['$id'] | Should -BeExactly 'http://csrc.nist.gov/ns/oscal/1.2.3/oscal-ar-schema.json'
    }

    It 'keeps the CloudEvents v1.0.2 schema bytes and draft unchanged' {
        (Get-FileHash -LiteralPath $script:CloudEventsSchemaPath -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly 'e28a6d252d7b7238d176618f6bbf6cde570b26a867bc5241563aed34c9dd1d83'
        $schema = Read-EvidenceJson -Path $script:CloudEventsSchemaPath
        $schema['$schema'] | Should -BeExactly 'http://json-schema.org/draft-07/schema#'
    }

    It 'pins the Forge OTLP schema as JSON Schema 2020-12 at its raw repository id' {
        $schema = Read-EvidenceJson -Path $script:OtlpSchemaPath
        $schema['$schema'] | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
        $schema['$id'] | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/otlp-spans-subset.schema.json'
        [bool](Test-Json -Json '{}' -SchemaFile $script:OtlpSchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'accepts each valid fixture' {
        [bool](Test-Json -Json (Get-Content -LiteralPath (Join-Path $script:FixtureDir 'valid/oscal-assessment-results.json') -Raw) -SchemaFile $script:OscalSchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
        [bool](Test-Json -Json (Get-Content -LiteralPath (Join-Path $script:FixtureDir 'valid/otel-spans.json') -Raw) -SchemaFile $script:OtlpSchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
        Test-CloudEventDocument -Text (Get-Content -LiteralPath (Join-Path $script:FixtureDir 'valid/cloudevents.ndjson') -Raw) -RunId 'drill-synthetic-0001' -Prefix 'forge.resilience' | Should -BeTrue
    }

    It 'rejects an OSCAL instance that is missing import-ap' {
        [bool](Test-Json -Json (Get-Content -LiteralPath (Join-Path $script:FixtureDir 'invalid/oscal-missing-import-ap.json') -Raw) -SchemaFile $script:OscalSchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'rejects <Name>' -ForEach $script:OtlpMutant {
        [bool](Test-Json -Json (Get-Content -LiteralPath (Join-Path $script:FixtureDir $Relative) -Raw) -SchemaFile $script:OtlpSchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'rejects a CloudEvents specversion other than 1.0 even though the upstream schema is structurally permissive' {
        Test-CloudEventDocument -Text (Get-Content -LiteralPath (Join-Path $script:FixtureDir 'invalid/cloudevents-wrong-specversion.ndjson') -Raw) -RunId 'drill-synthetic-0001' -Prefix 'forge.resilience' | Should -BeFalse
    }
}

Describe 'EvidenceFormats converters' {
    It 'exports the three pinned converter names' {
        $names = @(Get-Command -Module EvidenceFormats | ForEach-Object Name | Sort-Object)
        $names | Should -Contain 'ConvertTo-OscalAssessmentResults'
        $names | Should -Contain 'ConvertTo-CloudEventsNdjson'
        $names | Should -Contain 'ConvertTo-OtlpSpans'
    }

    It 'converts bundle-only data to the pinned OSCAL vector with controls sourced only from mappings' {
        $run = Get-RunFixture
        $actual = ConvertTo-OscalAssessmentResults -Run $run -GeneratedAt '2026-10-20T10:38:02Z'
        $expected = Read-EvidenceJson -Path (Join-Path $script:FixtureDir 'valid/oscal-assessment-results.json')
        (Get-CanonicalText -Value $actual) | Should -BeExactly (Get-CanonicalText -Value $expected)
        [bool](Test-Json -Json (Get-CanonicalText -Value $actual) -SchemaFile $script:OscalSchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
        $selection = @($actual['assessment-results']['results'][0]['reviewed-controls']['control-selections'] | ForEach-Object { $_['include-controls'] } | ForEach-Object { $_['control-id'] } | Sort-Object -Unique)
        ($selection -join ',') | Should -BeExactly ((Get-ExpectedControlId -Run $run) -join ',')
    }

    It 'refuses an OSCAL mapping with no control identifier before returning an invalid document' {
        $run = Get-RunFixture
        $run['Mappings'][0]['controls'] = [object[]]@()
        { ConvertTo-OscalAssessmentResults -Run $run -GeneratedAt '2026-10-20T10:38:02Z' } | Should -Throw -ExpectedMessage '*control*'
    }

    It 'writes the exact deterministic CloudEvents NDJSON vector with default and custom prefixes' {
        $run = Get-RunFixture
        $actual = ConvertTo-CloudEventsNdjson -Run $run -GeneratedAt '2026-10-20T10:40:00Z'
        $expected = (Get-Content -LiteralPath (Join-Path $script:FixtureDir 'valid/cloudevents.ndjson') -Raw) -replace "`r`n", "`n"
        $actual | Should -BeExactly $expected
        Test-CloudEventDocument -Text $actual -RunId $run['Id'] -Prefix 'forge.resilience' | Should -BeTrue
        $custom = ConvertTo-CloudEventsNdjson -Run $run -GeneratedAt '2026-10-20T10:40:00Z' -TypePrefix 'sample.events'
        Test-CloudEventDocument -Text $custom -RunId $run['Id'] -Prefix 'sample.events' | Should -BeTrue
    }

    It 'puts neither seal, signature nor bundle hash in CloudEvents data' {
        $text = ConvertTo-CloudEventsNdjson -Run (Get-RunFixture) -GeneratedAt '2026-10-20T10:40:00Z'
        $text | Should -Not -Match 'seal|signature|bundleSha256|bundleHash'
        ($text -split "`n" | Where-Object { $_ }).Count | Should -Be 2
    }

    It 'refuses a CloudEvents type prefix that cannot produce the exact event type contract' {
        foreach ($prefix in @('', 'forge/resilience', ' forge.resilience')) {
            { ConvertTo-CloudEventsNdjson -Run (Get-RunFixture) -TypePrefix $prefix -GeneratedAt '2026-10-20T10:40:00Z' } | Should -Throw
        }
    }

    It 'converts bundle data to the pinned OTLP vector with one span per stage and module' {
        $run = Get-RunFixture
        $actual = ConvertTo-OtlpSpans -Run $run
        $expected = Read-EvidenceJson -Path (Join-Path $script:FixtureDir 'valid/otel-spans.json')
        (Get-CanonicalText -Value $actual) | Should -BeExactly (Get-CanonicalText -Value $expected)
        [bool](Test-Json -Json (Get-CanonicalText -Value $actual) -SchemaFile $script:OtlpSchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
        @($actual['resourceSpans'][0]['scopeSpans'][0]['spans']).Count | Should -Be 8
    }

    It 'derives trace and span ids with Get-EvidenceHash and never emits a customer identifier attribute' {
        $run = Get-RunFixture
        $otlp = ConvertTo-OtlpSpans -Run $run
        $spans = @($otlp['resourceSpans'][0]['scopeSpans'][0]['spans'])
        $expectedTrace = (Get-EvidenceHash -InputObject ([ordered]@{ runId = $run['Id']; scope = 'trace' })).Substring(0, 32)
        @($spans | Where-Object { $_['traceId'] -cne $expectedTrace }).Count | Should -Be 0
        foreach ($span in $spans) {
            $scope = if ($span['name'].StartsWith('stage:', [System.StringComparison]::Ordinal)) { 'span:stage:' + $span['name'].Substring(6) } else { 'span:module:' + $span['name'].Substring(7) }
            $expected = (Get-EvidenceHash -InputObject ([ordered]@{ runId = $run['Id']; scope = $scope })).Substring(0, 16)
            $span['spanId'] | Should -BeExactly $expected
            @($span['attributes'] | ForEach-Object { $_['key'] } | Where-Object { $_ -match 'customer|tenant|subscription|resourceId' }).Count | Should -Be 0
        }
    }

    It 'produces identical bytes for two calls with the same run, type prefix and generated time' {
        $run = Get-RunFixture
        $oscalOne = Get-CanonicalText -Value (ConvertTo-OscalAssessmentResults -Run $run -GeneratedAt '2026-10-20T10:38:02Z')
        $oscalTwo = Get-CanonicalText -Value (ConvertTo-OscalAssessmentResults -Run $run -GeneratedAt '2026-10-20T10:38:02Z')
        $cloudOne = ConvertTo-CloudEventsNdjson -Run $run -GeneratedAt '2026-10-20T10:40:00Z'
        $cloudTwo = ConvertTo-CloudEventsNdjson -Run $run -GeneratedAt '2026-10-20T10:40:00Z'
        $otelOne = Get-CanonicalText -Value (ConvertTo-OtlpSpans -Run $run)
        $otelTwo = Get-CanonicalText -Value (ConvertTo-OtlpSpans -Run $run)
        $oscalOne | Should -BeExactly $oscalTwo
        $cloudOne | Should -BeExactly $cloudTwo
        $otelOne | Should -BeExactly $otelTwo
    }
}

Describe 'optional evidence format stage modules' {
    It '<Id> has an entrypoint and a descriptor that validate' -ForEach $script:ModuleCase {
        $entry = Join-Path $script:ModuleDir "$Id.ps1"
        $descriptor = Join-Path $script:DescriptorDir "$Id.json"
        Test-Path -LiteralPath $entry -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath $descriptor -PathType Leaf | Should -BeTrue
        [bool](Test-Json -Json (Get-Content -LiteralPath $descriptor -Raw) -SchemaFile $script:DescriptorSchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It '<Id> is score/evidence-exporter, GA, native, off in every CELL type, advisory, not required, and network-free' -ForEach $script:ModuleCase {
        $descriptor = Read-EvidenceJson -Path (Join-Path $script:DescriptorDir "$Id.json")
        $descriptor['stage'] | Should -BeExactly 'score'
        $descriptor['class'] | Should -BeExactly 'evidence-exporter'
        $descriptor['maturity'] | Should -BeExactly 'ga'
        $descriptor['native'] | Should -BeTrue
        @($descriptor['identityRoles']).Count | Should -Be 0
        @($descriptor['egress']).Count | Should -Be 0
        foreach ($cell in $script:RuntimeCellType) {
            $default = $descriptor['defaults']['byCellType'][$cell]
            $default['enabled'] | Should -BeFalse
            $default['mode'] | Should -BeExactly 'advisory'
            $default['required'] | Should -BeFalse
        }
    }

    It '<Id> follows the stage-module entrypoint contract and calls no network or process command directly' -ForEach $script:ModuleCase {
        $path = Join-Path $script:ModuleDir "$Id.ps1"
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0
        (@($tree.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ',') | Should -BeExactly 'Context,Options,Preflight'
        $called = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -in $script:Forbidden })
        @($called).Count | Should -Be 0
    }

    It 'runs all three modules from bundle data only and writes each artifact under evidence/work' {
        $case = New-FormatModuleCase
        foreach ($item in $script:RuntimeModuleCase) {
            $options = if ($item.Id -ceq 'cloudevents-emitter') { @{ typePrefix = 'forge.resilience' } } else { @{} }
            $result = & (Join-Path $script:ModuleDir "$($item.Id).ps1") -Context $case.Context -Options $options
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.module.id | Should -BeExactly $item.Id
            $result.coverage.state | Should -BeExactly 'complete' -Because (ConvertTo-CanonicalJson -InputObject $result)
            Test-Path -LiteralPath (Join-Path $case.Artifacts $item.Relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)) -PathType Leaf | Should -BeTrue
        }
    }

    It 'writes nothing under -WhatIf and answers not-applicable(whatif)' {
        foreach ($item in $script:RuntimeModuleCase) {
            $case = New-FormatModuleCase
            $before = @(Get-ChildItem -LiteralPath $case.Root -File -Recurse -Force | ForEach-Object FullName)
            $options = if ($item.Id -ceq 'cloudevents-emitter') { @{ typePrefix = 'forge.resilience' } } else { @{} }
            $result = & (Join-Path $script:ModuleDir "$($item.Id).ps1") -Context $case.Context -Options $options -WhatIf
            $result.coverage.state | Should -BeExactly 'not-applicable'
            $result.coverage.reason | Should -BeExactly 'whatif'
            (@(Get-ChildItem -LiteralPath $case.Root -File -Recurse -Force | ForEach-Object FullName) -join ',') | Should -BeExactly ($before -join ',')
        }
    }

    It 'returns unavailable(engine-error) and writes no OSCAL file when its own output cannot validate' {
        $case = New-FormatModuleCase
        Mock -ModuleName EvidenceFormats -CommandName ConvertTo-OscalAssessmentResults -MockWith { [ordered]@{ invalid = $true } }
        $result = & (Join-Path $script:ModuleDir 'oscal-exporter.ps1') -Context $case.Context
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        Test-Path -LiteralPath (Join-Path $case.Artifacts 'evidence/work/oscal/assessment-results.json') | Should -BeFalse
    }
}
