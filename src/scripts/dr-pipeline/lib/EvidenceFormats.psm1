#Requires -Version 7.4

<#
.SYNOPSIS
    Optional OSCAL, CloudEvents and OTLP/JSON projections of one Forge evidence run.

.DESCRIPTION
    The converters in this module take the bundle Run hand-off as data and call no network or customer service. They use
    Get-EvidenceHash for every derived identifier, write no customer identifier and return deterministic bytes for the same
    run and generation time. The three Invoke commands are the stage-module implementations for oscal-exporter,
    cloudevents-emitter and otel-spans: they read Get-EvidenceRun, validate their own output, then create one file under
    evidence/work. Existing evidence-format files are never overwritten.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'EvidenceCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'EvidenceBundle.psm1')

$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$script:StageOrder = [string[]]@('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
$script:CellType = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics'),
    [System.StringComparer]::Ordinal)
$script:RunIdRule = [regex]::new('\A[a-z0-9][a-z0-9-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:TypePrefixRule = [regex]::new('\A[a-z0-9](?:[a-z0-9.-]{0,126}[a-z0-9])?\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:InstantRule = [regex]::new('\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:OscalSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'vendored', 'oscal_assessment-results_schema.json'))
$script:CloudEventsSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'vendored', 'cloudevents.json'))
$script:OtlpSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'otlp-spans-subset.schema.json'))
$script:OscalSchemaId = 'http://csrc.nist.gov/ns/oscal/1.2.3/oscal-ar-schema.json'
$script:CloudTypePrefix = 'forge.resilience'
$script:ModuleStage = 'score'
$script:ModuleClass = 'evidence-exporter'
$script:ModuleVersion = '1.0.0'
$script:ModuleMaturity = 'ga'
$script:ReasonCustomerConfig = 'customer-config'
$script:ReasonEngineError = 'engine-error'
$script:ReasonWhatIf = 'whatif'

function New-EvidenceFormatError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates an ErrorRecord and changes no state.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message
    )

    $exception = [System.InvalidOperationException]::new($Message)
    $exception.Data['Reason'] = $Reason
    [System.Management.Automation.ErrorRecord]::new(
        $exception,
        'EvidenceFormatInvalid',
        [System.Management.Automation.ErrorCategory]::InvalidData,
        $Reason)
}

function ConvertTo-FormatMemberMap {
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, object]])]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject) { return $null }
    $members = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ($key -isnot [string]) { return $null }
            $members[[string]$key] = $InputObject[$key]
        }
        return $members
    }
    if ($InputObject.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $InputObject.PSObject.Properties) { $members[$property.Name] = $property.Value }
        return $members
    }
    $null
}

function Get-FormatMember {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    $members = ConvertTo-FormatMemberMap -InputObject $InputObject
    if ($null -ne $members -and $members.ContainsKey($Name)) { return , $members[$Name] }
    $null
}

function Test-FormatList {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IList] -and $Value -isnot [string]
}

function Get-FormatInstant {
    [CmdletBinding()]
    [OutputType([datetimeoffset])]
    param([AllowNull()][object]$Text, [Parameter(Mandatory)][string]$Name)

    if ($Text -isnot [string] -or -not $script:InstantRule.IsMatch($Text)) {
        throw (New-EvidenceFormatError -Reason 'timestamp' -Message "$Name is not an ISO 8601 timestamp with a time zone.")
    }
    $instant = [datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse($Text, $script:Invariant, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$instant)) {
        throw (New-EvidenceFormatError -Reason 'timestamp' -Message "$Name is not a real ISO 8601 timestamp.")
    }
    $instant
}

function Format-FormatInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetimeoffset]$Instant)

    $text = $Instant.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", $script:Invariant)
    $text = $text -replace '\.0000000Z$', 'Z'
    $text -replace '(\.\d*?[1-9])0+Z$', '$1Z'
}

function Get-FormatResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Result, [Parameter(Mandatory)][int]$Index)

    $check = Test-StageModuleResult -Result $Result
    if (-not $check.Valid) {
        throw (New-EvidenceFormatError -Reason 'result' -Message "Result $Index does not satisfy the stage-result contract.")
    }
    $version = [string](Get-FormatMember -InputObject $Result -Name 'schemaVersion')
    $module = if ($version -ceq '1.0') { Get-FormatMember -InputObject $Result -Name 'engine' } else { Get-FormatMember -InputObject $Result -Name 'module' }
    $stage = if ($version -ceq '1.0') { 'scan' } else { [string](Get-FormatMember -InputObject $Result -Name 'stage') }
    $moduleId = [string](Get-FormatMember -InputObject $module -Name 'id')
    $startedText = [string](Get-FormatMember -InputObject $Result -Name 'startedAt')
    $completedText = [string](Get-FormatMember -InputObject $Result -Name 'completedAt')
    $started = Get-FormatInstant -Text $startedText -Name "result $Index startedAt"
    $completed = Get-FormatInstant -Text $completedText -Name "result $Index completedAt"
    if ($completed -lt $started) {
        throw (New-EvidenceFormatError -Reason 'result' -Message "Result $Index completes before it starts.")
    }
    $coverage = Get-FormatMember -InputObject $Result -Name 'coverage'
    $coverageState = [string](Get-FormatMember -InputObject $coverage -Name 'state')
    $findings = Get-FormatMember -InputObject $Result -Name 'findings'
    $measurements = Get-FormatMember -InputObject $Result -Name 'measurements'
    [pscustomobject][ordered]@{
        Stage          = $stage
        ModuleId       = $moduleId
        StartedAt      = $started
        CompletedAt    = $completed
        CoverageState  = $coverageState
        FindingCount   = [int]@($findings).Count
        Measurements   = if ($null -eq $measurements) { [object[]]@() } else { [object[]]@($measurements) }
    }
}

function Get-FormatRun {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Run)

    Assert-EvidenceContent -InputObject $Run -Name 'format-input.json'
    $members = ConvertTo-FormatMemberMap -InputObject $Run
    if ($null -eq $members) {
        throw (New-EvidenceFormatError -Reason 'run-type' -Message 'The evidence input is not an object.')
    }
    foreach ($name in @('Id', 'CellType', 'StartedAt', 'CompletedAt', 'ManifestName', 'Results')) {
        if (-not $members.ContainsKey($name)) {
            throw (New-EvidenceFormatError -Reason 'run-member' -Message "The evidence input has no $name member.")
        }
    }
    $runId = $members['Id']
    if ($runId -isnot [string] -or -not $script:RunIdRule.IsMatch($runId)) {
        throw (New-EvidenceFormatError -Reason 'run-id' -Message 'The run id is not a lowercase Forge run identifier.')
    }
    $cellType = $members['CellType']
    if ($cellType -isnot [string] -or -not $script:CellType.Contains($cellType)) {
        throw (New-EvidenceFormatError -Reason 'cell-type' -Message 'The cell type is not one of the evidence contract cell types.')
    }
    $started = Get-FormatInstant -Text $members['StartedAt'] -Name 'StartedAt'
    $completed = Get-FormatInstant -Text $members['CompletedAt'] -Name 'CompletedAt'
    if ($completed -lt $started) {
        throw (New-EvidenceFormatError -Reason 'run-time' -Message 'CompletedAt is before StartedAt.')
    }
    if (-not (Test-FormatList -Value $members['Results']) -or @($members['Results']).Count -eq 0) {
        throw (New-EvidenceFormatError -Reason 'results' -Message 'The evidence input has no stage result.')
    }
    $results = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($result in @($members['Results'])) {
        $results.Add((Get-FormatResult -Result $result -Index $index))
        $index++
    }
    $mappings = [object[]]@()
    if ($members.ContainsKey('Mappings') -and $null -ne $members['Mappings']) {
        if (-not (Test-FormatList -Value $members['Mappings'])) {
            throw (New-EvidenceFormatError -Reason 'mappings' -Message 'Mappings is not a list.')
        }
        $mappings = [object[]]@($members['Mappings'])
    }
    $score = if ($members.ContainsKey('Score')) { $members['Score'] } else { $null }
    if ($null -ne $score -and $null -eq (ConvertTo-FormatMemberMap -InputObject $score)) {
        throw (New-EvidenceFormatError -Reason 'score' -Message 'Score is not an object.')
    }
    [pscustomobject][ordered]@{
        Id          = $runId
        CellType    = $cellType
        StartedAt   = $started
        CompletedAt = $completed
        ManifestName = [string]$members['ManifestName']
        Results     = $results.ToArray()
        Mappings    = $mappings
        Score       = $score
    }
}

function Get-FormatGeneratedInstant {
    [CmdletBinding()]
    [OutputType([datetimeoffset])]
    param([AllowNull()][string]$GeneratedAt, [Parameter(Mandatory)][datetimeoffset]$Default)

    if ([string]::IsNullOrEmpty($GeneratedAt)) { return $Default }
    Get-FormatInstant -Text $GeneratedAt -Name 'GeneratedAt'
}

function New-FormatUuid {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It derives an identifier in memory.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][string]$Scope)

    $characters = (Get-EvidenceHash -InputObject ([ordered]@{ runId = $RunId; scope = $Scope })).Substring(0, 32).ToCharArray()
    $characters[12] = '4'
    $characters[16] = '8'
    $hex = -join $characters
    '{0}-{1}-{2}-{3}-{4}' -f $hex.Substring(0, 8), $hex.Substring(8, 4), $hex.Substring(12, 4), $hex.Substring(16, 4), $hex.Substring(20, 12)
}

function Get-FormatHashId {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$Scope,
        [Parameter(Mandatory)][ValidateRange(1, 64)][int]$Length
    )

    $identifier = (Get-EvidenceHash -InputObject ([ordered]@{ runId = $RunId; scope = $Scope })).Substring(0, $Length).ToCharArray()
    if (@($identifier | Where-Object { $_ -cne '0' }).Count -eq 0) { $identifier[$identifier.Length - 1] = '1' }
    -join $identifier
}

function Get-OscalControlSelection {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $selection = [System.Collections.Generic.List[object]]::new()
    $mappingRows = [object[]]@($Run.Mappings | ForEach-Object {
            $map = ConvertTo-FormatMemberMap -InputObject $_
            if ($null -eq $map -or -not $map.ContainsKey('id') -or $map['id'] -isnot [string]) {
                throw (New-EvidenceFormatError -Reason 'mapping' -Message 'A compliance mapping is not an object with an id.')
            }
            [pscustomobject]@{ Id = $map['id']; Mapping = $_; Map = $map }
        } | Sort-Object -Property Id)
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($row in $mappingRows) {
        if (-not $row.Map.ContainsKey('controls') -or -not (Test-FormatList -Value $row.Map['controls'])) {
            throw (New-EvidenceFormatError -Reason 'mapping' -Message 'A compliance mapping has no control list.')
        }
        $controls = [System.Collections.Generic.List[object]]::new()
        foreach ($control in @($row.Map['controls'])) {
            $id = [string](Get-FormatMember -InputObject $control -Name 'id')
            if ([string]::IsNullOrEmpty($id)) {
                throw (New-EvidenceFormatError -Reason 'control' -Message 'A compliance mapping control has no identifier.')
            }
            $controls.Add([pscustomobject]@{ Id = $id })
        }
        $ordered = @($controls | Sort-Object -Property Id)
        if ($ordered.Count -eq 0) { continue }
        $include = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $ordered) {
            if ($seen.Add($item.Id)) { $include.Add([ordered]@{ 'control-id' = $item.Id }) }
        }
        if ($include.Count -eq 0) { continue }
        $selection.Add([ordered]@{
                description        = "Controls from mapping $($row.Id)."
                props              = [object[]]@([ordered]@{ name = 'forge.mapping.id'; value = $row.Id })
                'include-controls' = $include.ToArray()
            })
    }
    if ($selection.Count -eq 0) {
        throw (New-EvidenceFormatError -Reason 'control' -Message 'The compliance mappings contain no control identifier.')
    }
    $selection.ToArray()
}

function ConvertTo-FormatSummary {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $findingCount = 0
    $measurementCount = 0
    foreach ($result in @($Run.Results)) {
        $findingCount += $result.FindingCount
        $measurementCount += @($result.Measurements).Count
    }
    $scoreResult = 'unknown'
    $scoreOverall = $null
    if ($null -ne $Run.Score) {
        $overallResult = Get-FormatMember -InputObject $Run.Score -Name 'overallResult'
        if ($overallResult -is [string] -and $overallResult.Length -gt 0) { $scoreResult = $overallResult }
        $scoreOverall = Get-FormatMember -InputObject $Run.Score -Name 'overall'
    }
    [pscustomobject][ordered]@{
        ResultCount      = [int]@($Run.Results).Count
        MeasurementCount = $measurementCount
        FindingCount     = $findingCount
        MappingCount     = [int]@($Run.Mappings).Count
        ScoreOverall     = $scoreOverall
        ScoreResult      = $scoreResult
    }
}

function ConvertTo-OscalAssessmentResults {
    <#
    .SYNOPSIS
        Converts one evidence Run to an OSCAL v1.2.3 assessment-results document.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'AssessmentResults is the public name that the evidence contract pins.')]
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][object]$Run,
        [string]$GeneratedAt
    )

    $evidenceRun = Get-FormatRun -Run $Run
    $summary = ConvertTo-FormatSummary -Run $evidenceRun
    $generated = Get-FormatGeneratedInstant -GeneratedAt $GeneratedAt -Default $evidenceRun.CompletedAt
    $generatedText = Format-FormatInstant -Instant $generated
    $properties = [System.Collections.Generic.List[object]]::new()
    $properties.Add([ordered]@{ name = 'forge.run.id'; value = $evidenceRun.Id })
    $properties.Add([ordered]@{ name = 'forge.result.count'; value = [string]$summary.ResultCount })
    $properties.Add([ordered]@{ name = 'forge.measurement.count'; value = [string]$summary.MeasurementCount })
    if ($null -ne $summary.ScoreOverall) {
        $scoreText = if ($summary.ScoreOverall -is [System.IFormattable]) { $summary.ScoreOverall.ToString($null, $script:Invariant) } else { [string]$summary.ScoreOverall }
        $properties.Add([ordered]@{ name = 'forge.score.overall'; value = $scoreText })
    }

    $document = [ordered]@{
        '$schema' = $script:OscalSchemaId
        'assessment-results' = [ordered]@{
            uuid = New-FormatUuid -RunId $evidenceRun.Id -Scope 'oscal:document'
            metadata = [ordered]@{
                title = "Forge evidence assessment results for $($evidenceRun.Id)"
                'last-modified' = $generatedText
                version = '1.0.0'
                'oscal-version' = '1.2.3'
            }
            'import-ap' = [ordered]@{ href = "urn:forge:assessment-plan:$($evidenceRun.Id)" }
            results = [object[]]@(
                [ordered]@{
                    uuid = New-FormatUuid -RunId $evidenceRun.Id -Scope "oscal:result:$($evidenceRun.Id)"
                    title = 'Forge drill evidence results'
                    description = "Forge stage results, measurements and score for drill $($evidenceRun.Id)."
                    start = Format-FormatInstant -Instant $evidenceRun.StartedAt
                    end = Format-FormatInstant -Instant $evidenceRun.CompletedAt
                    props = $properties.ToArray()
                    'reviewed-controls' = [ordered]@{
                        description = 'Controls selected only from the Forge compliance mappings.'
                        'control-selections' = [object[]]@(Get-OscalControlSelection -Run $evidenceRun)
                    }
                }
            )
        }
    }
    if (-not (Test-OscalOutput -Value $document)) {
        throw (New-EvidenceFormatError -Reason 'schema' -Message 'The OSCAL output does not satisfy the vendored assessment-results schema.')
    }
    $document
}

function ConvertTo-CloudEventsNdjson {
    <#
    .SYNOPSIS
        Converts one evidence Run to exactly two CloudEvents v1.0 JSON lines.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][object]$Run,
        [string]$GeneratedAt,
        [string]$TypePrefix = $script:CloudTypePrefix
    )

    $evidenceRun = Get-FormatRun -Run $Run
    if (-not $script:TypePrefixRule.IsMatch($TypePrefix) -or $TypePrefix.Contains('..')) {
        throw (New-EvidenceFormatError -Reason 'type-prefix' -Message 'The CloudEvents type prefix is not a lowercase token sequence.')
    }
    $generated = Get-FormatGeneratedInstant -GeneratedAt $GeneratedAt -Default $evidenceRun.CompletedAt
    $summary = ConvertTo-FormatSummary -Run $evidenceRun
    $completedType = "$TypePrefix.drill.completed"
    $assembledType = "$TypePrefix.evidence.assembled"
    $common = [ordered]@{
        source = "/forge/drills/$($evidenceRun.Id)"
        specversion = '1.0'
        subject = "drills/$($evidenceRun.Id)"
        datacontenttype = 'application/json'
    }
    $completedData = [ordered]@{
        cellType = $evidenceRun.CellType
        findingCount = $summary.FindingCount
        mappingCount = $summary.MappingCount
        measurementCount = $summary.MeasurementCount
        resultCount = $summary.ResultCount
        runId = $evidenceRun.Id
        scoreResult = $summary.ScoreResult
    }
    $assembledData = [ordered]@{
        cellType = $evidenceRun.CellType
        formatCount = 2
        mappingCount = $summary.MappingCount
        measurementCount = $summary.MeasurementCount
        resultCount = $summary.ResultCount
        runId = $evidenceRun.Id
        scoreResult = $summary.ScoreResult
    }
    $completed = [ordered]@{}
    foreach ($pair in $common.GetEnumerator()) { $completed[$pair.Key] = $pair.Value }
    $completed['id'] = Get-FormatHashId -RunId $evidenceRun.Id -Scope ("cloudevent:$completedType") -Length 64
    $completed['time'] = Format-FormatInstant -Instant $evidenceRun.CompletedAt
    $completed['type'] = $completedType
    $completed['data'] = $completedData
    $assembled = [ordered]@{}
    foreach ($pair in $common.GetEnumerator()) { $assembled[$pair.Key] = $pair.Value }
    $assembled['id'] = Get-FormatHashId -RunId $evidenceRun.Id -Scope ("cloudevent:$assembledType") -Length 64
    $assembled['time'] = Format-FormatInstant -Instant $generated
    $assembled['type'] = $assembledType
    $assembled['data'] = $assembledData

    $line = @(
        (ConvertTo-CanonicalJson -InputObject $completed)
        (ConvertTo-CanonicalJson -InputObject $assembled)
    )
    $text = ($line -join "`n") + "`n"
    if (-not (Test-CloudEventsOutput -Text $text -RunId $evidenceRun.Id -TypePrefix $TypePrefix)) {
        throw (New-EvidenceFormatError -Reason 'schema' -Message 'The CloudEvents output does not satisfy the Forge CloudEvents contract.')
    }
    $text
}

function New-OtlpStringAttribute {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates an attribute in memory.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Value
    )

    [ordered]@{ key = $Key; value = [ordered]@{ stringValue = $Value } }
}

function Get-OtlpAttribute {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Run,
        [string]$Stage,
        [string]$ModuleId,
        [string]$CoverageState
    )

    $attributes = [System.Collections.Generic.List[object]]::new()
    $attributes.Add((New-OtlpStringAttribute -Key 'forge.run.id' -Value $Run.Id))
    $attributes.Add((New-OtlpStringAttribute -Key 'forge.cell.type' -Value $Run.CellType))
    if (-not [string]::IsNullOrEmpty($Stage)) { $attributes.Add((New-OtlpStringAttribute -Key 'forge.stage' -Value $Stage)) }
    if (-not [string]::IsNullOrEmpty($ModuleId)) {
        $attributes.Add((New-OtlpStringAttribute -Key 'forge.module.id' -Value $ModuleId))
        if (-not [string]::IsNullOrEmpty($CoverageState)) { $attributes.Add((New-OtlpStringAttribute -Key 'forge.coverage.state' -Value $CoverageState)) }
    }
    $attributes.ToArray()
}

function ConvertTo-UnixNano {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetimeoffset]$Instant)

    (([long]($Instant.UtcTicks - [datetimeoffset]::UnixEpoch.UtcTicks)) * 100).ToString($script:Invariant)
}

function Get-OtlpStatusCode {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string]$CoverageState)

    switch ($CoverageState) {
        'complete' { 1; return }
        'not-applicable' { 0; return }
        default { 2; return }
    }
}

function New-OtlpSpan {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates an OTLP object in memory.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][string]$TraceId,
        [Parameter(Mandatory)][string]$SpanId,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][pscustomobject]$Run,
        [Parameter(Mandatory)][datetimeoffset]$Started,
        [Parameter(Mandatory)][datetimeoffset]$Completed,
        [Parameter(Mandatory)][string]$Stage,
        [string]$ModuleId,
        [Parameter(Mandatory)][string]$CoverageState,
        [string]$ParentSpanId
    )

    $span = [ordered]@{
        traceId = $TraceId
        spanId = $SpanId
    }
    if (-not [string]::IsNullOrEmpty($ParentSpanId)) { $span['parentSpanId'] = $ParentSpanId }
    $span['name'] = $Name
    $span['kind'] = 1
    $span['startTimeUnixNano'] = ConvertTo-UnixNano -Instant $Started
    $span['endTimeUnixNano'] = ConvertTo-UnixNano -Instant $Completed
    $span['attributes'] = Get-OtlpAttribute -Run $Run -Stage $Stage -ModuleId $ModuleId -CoverageState $CoverageState
    $span['status'] = [ordered]@{ code = Get-OtlpStatusCode -CoverageState $CoverageState }
    $span
}

function ConvertTo-OtlpSpans {
    <#
    .SYNOPSIS
        Converts one evidence Run to the closed Forge OTLP/JSON span subset.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Spans is the public name that the evidence contract pins.')]
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][object]$Run)

    $evidenceRun = Get-FormatRun -Run $Run
    $traceId = Get-FormatHashId -RunId $evidenceRun.Id -Scope 'trace' -Length 32
    $spans = [System.Collections.Generic.List[object]]::new()
    foreach ($stage in $script:StageOrder) {
        $stageResult = [object[]]@($evidenceRun.Results | Where-Object { $_.Stage -ceq $stage } | Sort-Object -Property ModuleId)
        if ($stageResult.Count -eq 0) { continue }
        $started = @($stageResult | Sort-Object -Property StartedAt)[0].StartedAt
        $completed = @($stageResult | Sort-Object -Property CompletedAt -Descending)[0].CompletedAt
        $stageState = if (@($stageResult | Where-Object { $_.CoverageState -ceq 'unavailable' -or $_.CoverageState -ceq 'partial' -or $_.CoverageState -ceq 'skipped' }).Count -gt 0) { 'unavailable' } elseif (@($stageResult | Where-Object { $_.CoverageState -ceq 'not-applicable' }).Count -eq $stageResult.Count) { 'not-applicable' } else { 'complete' }
        $stageSpanId = Get-FormatHashId -RunId $evidenceRun.Id -Scope "span:stage:$stage" -Length 16
        $spans.Add((New-OtlpSpan -TraceId $traceId -SpanId $stageSpanId -Name "stage:$stage" -Run $evidenceRun -Started $started -Completed $completed -Stage $stage -CoverageState $stageState))
        foreach ($result in $stageResult) {
            $moduleSpanId = Get-FormatHashId -RunId $evidenceRun.Id -Scope "span:module:$($result.ModuleId)" -Length 16
            $spans.Add((New-OtlpSpan -TraceId $traceId -SpanId $moduleSpanId -Name "module:$($result.ModuleId)" -Run $evidenceRun -Started $result.StartedAt -Completed $result.CompletedAt -Stage $stage -ModuleId $result.ModuleId -CoverageState $result.CoverageState -ParentSpanId $stageSpanId))
        }
    }
    if ($spans.Count -eq 0) {
        throw (New-EvidenceFormatError -Reason 'spans' -Message 'The run contains no stage or module span.')
    }
    $document = [ordered]@{
        resourceSpans = [object[]]@(
            [ordered]@{
                resource = [ordered]@{ attributes = Get-OtlpAttribute -Run $evidenceRun }
                scopeSpans = [object[]]@(
                    [ordered]@{
                        scope = [ordered]@{ name = 'forge.evidence-formats'; version = '1.0.0' }
                        spans = $spans.ToArray()
                    }
                )
            }
        )
    }
    if (-not (Test-OtlpOutput -Value $document)) {
        throw (New-EvidenceFormatError -Reason 'schema' -Message 'The OTLP output does not satisfy the Forge subset schema.')
    }
    $document
}

function Test-OscalOutput {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    try {
        $text = ConvertTo-CanonicalJson -InputObject $Value
        [bool](Test-Json -Json $text -SchemaFile $script:OscalSchemaPath -ErrorAction SilentlyContinue)
    }
    catch { $false }
}

function Test-CloudEventsOutput {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][string]$Text,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$TypePrefix
    )

    if ([string]::IsNullOrEmpty($Text) -or -not $Text.EndsWith("`n", [System.StringComparison]::Ordinal)) { return $false }
    $line = @($Text.Substring(0, $Text.Length - 1) -split "`n" -replace "`r$", '')
    if ($line.Count -ne 2 -or @($line | Where-Object { [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) { return $false }
    $type = @("$TypePrefix.drill.completed", "$TypePrefix.evidence.assembled")
    for ($index = 0; $index -lt $line.Count; $index++) {
        if (-not [bool](Test-Json -Json $line[$index] -SchemaFile $script:CloudEventsSchemaPath -ErrorAction SilentlyContinue)) { return $false }
        try { $cloudEvent = Read-EvidenceJson -Json $line[$index] }
        catch { return $false }
        if ([string](Get-FormatMember -InputObject $cloudEvent -Name 'specversion') -cne '1.0') { return $false }
        if ([string](Get-FormatMember -InputObject $cloudEvent -Name 'source') -cne "/forge/drills/$RunId") { return $false }
        if ([string](Get-FormatMember -InputObject $cloudEvent -Name 'type') -cne $type[$index]) { return $false }
        $data = Get-FormatMember -InputObject $cloudEvent -Name 'data'
        if ($null -eq (ConvertTo-FormatMemberMap -InputObject $data)) { return $false }
        if ((ConvertTo-CanonicalJson -InputObject $data) -match 'seal|signature|bundleSha256|bundleHash') { return $false }
    }
    $true
}

function Test-OtlpOutput {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    try {
        $text = ConvertTo-CanonicalJson -InputObject $Value
        [bool](Test-Json -Json $text -SchemaFile $script:OtlpSchemaPath -ErrorAction SilentlyContinue)
    }
    catch { $false }
}

function Get-EvidenceFormatNow {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow
}

function New-EvidenceFormatModuleResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It creates a stage-module result in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ModuleId,
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'unavailable', 'not-applicable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [object[]]$Finding = @(),
        [string]$ArtifactPath
    )

    $completed = Get-EvidenceFormatNow
    if ($completed -lt $Started) { $completed = $Started }
    $argument = @{
        Stage = $script:ModuleStage
        ModuleId = $ModuleId
        ModuleVersion = $script:ModuleVersion
        ModuleClass = $script:ModuleClass
        Maturity = $script:ModuleMaturity
        StartedAt = $Started
        CompletedAt = $completed
        CoverageState = $State
        Finding = $Finding
    }
    if (-not [string]::IsNullOrEmpty($Reason)) { $argument['Reason'] = $Reason }
    if ($State -ceq 'complete') { $argument['Scope'] = @{ unit = 'format'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } }
    if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $argument['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @argument
}

function Get-EvidenceFormatPlan {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Format,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$Options
    )

    $context = ConvertTo-FormatMemberMap -InputObject $Context
    $directory = $null
    if ($null -ne $context -and $context.ContainsKey('ArtifactsDir') -and $context['ArtifactsDir'] -is [string] -and $context['ArtifactsDir'].Length -gt 0) {
        try {
            $directory = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($context['ArtifactsDir'])
        }
        catch { $directory = $null }
    }
    $problem = $null
    $typePrefix = $script:CloudTypePrefix
    if ([string]::IsNullOrEmpty($directory) -or -not [System.IO.Directory]::Exists($directory)) {
        $problem = 'The context names no artifacts folder that exists.'
    }
    elseif (-not [System.IO.Directory]::Exists((Get-EvidencePath -Name WorkDirectory -BaseDirectory $directory))) {
        $problem = 'The folder evidence/work of the artifacts folder does not exist.'
    }
    elseif ($Format -ceq 'cloudevents') {
        foreach ($name in $Options.Keys) {
            if ($name -cne 'typePrefix') { $problem = 'The cloudevents module accepts only the typePrefix option.'; break }
        }
        if ($null -eq $problem -and $Options.ContainsKey('typePrefix')) {
            if ($Options['typePrefix'] -isnot [string]) { $problem = 'The typePrefix option is not text.' }
            else { $typePrefix = [string]$Options['typePrefix'] }
        }
        if ($null -eq $problem -and (-not $script:TypePrefixRule.IsMatch($typePrefix) -or $typePrefix.Contains('..'))) { $problem = 'The typePrefix option is not a lowercase token sequence.' }
    }
    elseif ($Options.Count -gt 0) { $problem = 'The module takes no option.' }

    $relative = switch ($Format) {
        'oscal' { [string](Get-EvidencePath -Name WorkDirectory) + '/' + [string](Get-EvidencePath -Name OscalDirectory) + '/assessment-results.json' }
        'cloudevents' { [string](Get-EvidencePath -Name WorkDirectory) + '/' + [string](Get-EvidencePath -Name CloudEventsFile) }
        'otlp' { [string](Get-EvidencePath -Name WorkDirectory) + '/otel/spans.json' }
        default { throw (New-EvidenceFormatError -Reason 'format' -Message 'The evidence format is not supported.') }
    }
    $target = if ($null -ne $directory) { [System.IO.Path]::Combine($directory, $relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)) } else { $null }
    if ($null -eq $problem -and $null -ne $target -and [System.IO.File]::Exists($target)) { $problem = 'The format artifact already exists; resume verifies it and the module never overwrites it.' }
    [pscustomobject][ordered]@{
        Format = $Format
        Problem = $problem
        ArtifactsDir = $directory
        RelativePath = $relative
        TargetPath = $target
        TypePrefix = $typePrefix
    }
}

function Get-EvidenceFormatPreflight {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $ok = $null -eq $Plan.Problem
    $row = [ordered]@{
        id = $script:ReasonCustomerConfig
        ok = $ok
        kind = $script:ReasonCustomerConfig
        message = if ($ok) { 'The artifacts folder, evidence/work and format options are ready.' } else { [string]$Plan.Problem }
    }
    if (-not $ok) { $row['remediation'] = 'Run the modules that create evidence/work, use the descriptor option defaults and do not pre-create the output file.' }
    [pscustomobject]$row
}

function Get-EvidenceFormatPayload {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Plan,
        [Parameter(Mandatory)][object]$Run,
        [Parameter(Mandatory)][string]$GeneratedAt
    )

    $bytes = switch ($Plan.Format) {
        'oscal' {
            $value = ConvertTo-OscalAssessmentResults -Run $Run -GeneratedAt $GeneratedAt
            if (-not (Test-OscalOutput -Value $value)) { throw (New-EvidenceFormatError -Reason 'schema' -Message 'The OSCAL module output is invalid.') }
            ConvertTo-CanonicalJson -InputObject $value -AsBytes
            break
        }
        'cloudevents' {
            $text = ConvertTo-CloudEventsNdjson -Run $Run -GeneratedAt $GeneratedAt -TypePrefix $Plan.TypePrefix
            $runId = [string](Get-FormatMember -InputObject $Run -Name 'Id')
            if (-not (Test-CloudEventsOutput -Text $text -RunId $runId -TypePrefix $Plan.TypePrefix)) { throw (New-EvidenceFormatError -Reason 'schema' -Message 'The CloudEvents module output is invalid.') }
            $script:Utf8NoBom.GetBytes($text)
            break
        }
        'otlp' {
            $value = ConvertTo-OtlpSpans -Run $Run
            if (-not (Test-OtlpOutput -Value $value)) { throw (New-EvidenceFormatError -Reason 'schema' -Message 'The OTLP module output is invalid.') }
            ConvertTo-CanonicalJson -InputObject $value -AsBytes
            break
        }
        default { throw (New-EvidenceFormatError -Reason 'format' -Message 'The evidence format is not supported.') }
    }
    Assert-EvidenceContent -Bytes $bytes -Name ([System.IO.Path]::GetFileName($Plan.TargetPath))
    [pscustomobject][ordered]@{ Bytes = [byte[]]$bytes }
}

function Write-EvidenceFormatFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The public Invoke command owns ShouldProcess and this helper only performs the approved write.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes
    )

    if ([System.IO.File]::Exists($Path)) {
        throw (New-EvidenceFormatError -Reason 'output-exists' -Message 'The format output already exists.')
    }
    $parent = [System.IO.Path]::GetDirectoryName($Path)
    [void][System.IO.Directory]::CreateDirectory($parent)
    $temporary = [System.IO.Path]::Combine($parent, ([System.IO.Path]::GetFileName($Path) + '.' + [guid]::NewGuid().ToString('N') + '.tmp'))
    try {
        [System.IO.File]::WriteAllBytes($temporary, $Bytes)
        [System.IO.File]::Move($temporary, $Path, $false)
    }
    catch {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
        throw (New-EvidenceFormatError -Reason 'write' -Message 'The format output could not be created.')
    }
}

function Get-EvidenceFormatRefusal {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord,
        [Parameter(Mandatory)][string]$ModuleId,
        [Parameter(Mandatory)][datetime]$Started
    )

    $name = if ($ErrorRecord.FullyQualifiedErrorId -cmatch '\A[A-Za-z]{1,64}\z') { $ErrorRecord.FullyQualifiedErrorId } else { 'EvidenceFormatError' }
    $finding = @(@{
            id = "$ModuleId-engine-error"
            severity = 'info'
            category = 'compliance'
            title = "The evidence format was not written: $name."
        })
    New-EvidenceFormatModuleResult -ModuleId $ModuleId -Started $Started -State unavailable -Reason $script:ReasonEngineError -Finding $finding
}

function Invoke-EvidenceFormatRequest {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The caller supplies its SupportsShouldProcess PSCmdlet and this helper delegates ShouldProcess to it.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'ShouldProcess is delegated to the caller PSCmdlet carried in Request.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Request)

    $started = Get-EvidenceFormatNow
    $plan = Get-EvidenceFormatPlan -Format $Request['Format'] -Context $Request['Context'] -Options $Request['Options']
    if ($Request['Preflight']) { return (Get-EvidenceFormatPreflight -Plan $plan) }
    if ($null -ne $plan.Problem) {
        return (New-EvidenceFormatModuleResult -ModuleId $Request['ModuleId'] -Started $started -State unavailable -Reason $script:ReasonCustomerConfig)
    }
    if (-not $Request['Caller'].ShouldProcess($plan.TargetPath, 'Create the evidence format artifact')) {
        return (New-EvidenceFormatModuleResult -ModuleId $Request['ModuleId'] -Started $started -State not-applicable -Reason $script:ReasonWhatIf)
    }

    try {
        $run = Get-EvidenceRun -ArtifactsDir $plan.ArtifactsDir -Context $Request['Context']
        if (@($run['Results']).Count -eq 0) {
            return (New-EvidenceFormatModuleResult -ModuleId $Request['ModuleId'] -Started $started -State unavailable -Reason $script:ReasonCustomerConfig)
        }
        $generatedAt = Format-FormatInstant -Instant ([datetimeoffset]$started)
        $payload = Get-EvidenceFormatPayload -Plan $plan -Run $run -GeneratedAt $generatedAt
        Write-EvidenceFormatFile -Path $plan.TargetPath -Bytes $payload.Bytes
    }
    catch { return (Get-EvidenceFormatRefusal -ErrorRecord $_ -ModuleId $Request['ModuleId'] -Started $started) }

    $finding = @(@{
            id = "$($Request['ModuleId'])-written"
            severity = 'info'
            category = 'compliance'
            title = 'The optional evidence format was written.'
            evidenceRef = $plan.RelativePath
        })
    New-EvidenceFormatModuleResult -ModuleId $Request['ModuleId'] -Started $started -State complete -Finding $finding -ArtifactPath $plan.RelativePath
}

function Invoke-OscalExporter {
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    Invoke-EvidenceFormatRequest -Request ([ordered]@{
            Format = 'oscal'
            ModuleId = 'oscal-exporter'
            Context = $Context
            Options = $Options
            Preflight = [bool]$Preflight
            Caller = $PSCmdlet
        })
}

function Invoke-CloudEventsEmitter {
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    Invoke-EvidenceFormatRequest -Request ([ordered]@{
            Format = 'cloudevents'
            ModuleId = 'cloudevents-emitter'
            Context = $Context
            Options = $Options
            Preflight = [bool]$Preflight
            Caller = $PSCmdlet
        })
}

function Invoke-OtelSpans {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Spans matches the otel-spans module id and the terminology of the evidence group.')]
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    Invoke-EvidenceFormatRequest -Request ([ordered]@{
            Format = 'otlp'
            ModuleId = 'otel-spans'
            Context = $Context
            Options = $Options
            Preflight = [bool]$Preflight
            Caller = $PSCmdlet
        })
}

Export-ModuleMember -Function ConvertTo-OscalAssessmentResults, ConvertTo-CloudEventsNdjson, ConvertTo-OtlpSpans, Invoke-OscalExporter, Invoke-CloudEventsEmitter, Invoke-OtelSpans
