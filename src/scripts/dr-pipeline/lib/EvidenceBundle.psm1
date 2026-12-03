#Requires -Version 7.4

<#
.SYNOPSIS
    EvidenceBundle: the writer of the evidence bundle of one drill.

.DESCRIPTION
    New-EvidenceBundle takes a Run (the members that RunMember lists), projects every stage result with ConvertTo-EvidenceResult (only the members of the stage-result contract are copied), copies the listed artifacts, hashes everything
    with Get-EvidenceHash, guards the content (Assert-EvidenceContent: the six canaries, 2,048 characters in a string, 1 MiB in an artifact, 20 MiB in a bundle), checks bundle.json against
    evidence-bundle.schema.json and writes bundle.json LAST, as the bytes of ConvertTo-CanonicalJson -AsBytes: its hash is the SHA-256 of those exact bytes. Every refusal happens before the first file is written,
    an output directory that holds a file is never written into, and a write that fails removes what this call had written. bundle.json holds no signature and no ledger reference: the detached seal/ folder
    beside it is written by ReportSigner.psm1 and LedgerAnchor.psm1.

    Get-EvidenceRun builds a Run from the files of an artifacts folder (a pure reader; another reader may replace it). Test-EvidenceBundle verifies a bundle directory (it only reads): the integrity of bundle.json and of
    every artifact, and the signature and the anchor through two verifier hooks, which ReportSigner.psm1 and LedgerAnchor.psm1 supply without editing this file. This module reads no clock, no random number and no
    GUID, so a bundle is a function of its Run: two runs with the same input write the same bytes.

    Typed errors are ErrorRecords whose FullyQualifiedErrorId is the name and whose Exception.Data['Reason'] is a word: EvidenceBundleInvalid, EvidencePathRefused, EvidenceOutDirNotEmpty and
    EvidenceBundleWriteFailed (the content guard raises EvidenceContentRejected and the serializer CanonicalJsonUnsupportedType). A message names the rule and never repeats a value.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'EvidenceCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

$script:SchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'evidence-bundle.schema.json'))
$script:BundleSchemaVersion = '1.0'
$script:LegacyResultVersion = '1.0'
# The stages in the order of the stage-result contract enum: the order of the results of a bundle.
$script:StageOrder = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
# The members of the Run, and the ones that every Run has.
$script:RunMember = @('Id', 'CellType', 'StartedAt', 'CompletedAt', 'ManifestName', 'Results', 'Measured', 'Score', 'Export', 'Mappings', 'Artifacts')
$script:RunRequired = @('Id', 'CellType', 'StartedAt', 'CompletedAt', 'ManifestName', 'Results')
$script:ArtifactMember = @('Path', 'SourcePath')
$script:MissingExportReason = 'no export observed'
$script:DefaultManifestName = 'unnamed'
# The files that Stage 6 writes into the artifacts folder and that Get-EvidenceRun reads when they are there.
$script:MeasuredFile = 'measured-recovery.json'
$script:ScoreFile = 'score-v2-result.json'
$script:StageRecordName = [regex]::new('\Astage-[A-Za-z0-9][A-Za-z0-9._-]{0,63}-result\.json\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
# The timestamp of the stage-result contract, read by a pattern and then by an exact parse (the schema checks the shape and not whether the date exists).
$script:InstantRule = [regex]::new(
    '\A(?<head>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.(?<fraction>[0-9]+))?(?<zone>Z|[+-][0-9]{2}:[0-9]{2})\z',
    [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
# The path rule of an artifact, in the order of the checks. The pattern of evidence-bundle.schema.json has the last word.
$script:DriveRule = [regex]::new('\A[A-Za-z]:', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:CharacterRule = [regex]::new('\A[A-Za-z0-9._/-]*\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:DeviceRule = [regex]::new('\A(?:con|prn|aux|nul|com[0-9]|lpt[0-9])(?:\.|\z)', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
$script:AllowedPathRule = [regex]::new('\A(?:report\.html|cloudevents\.ndjson|(?:results|oscal)/[^/]+\.json)\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:AllowedExtension = @('.json', '.html', '.ndjson')
# The schema, read once: its text and the pattern of an artifact path.
$script:Schema = $null
# The folder in which a verifier hook is looked up when no such command is loaded: the folder of this module (a test points it at a folder of its own).
$script:HookDirectory = $PSScriptRoot
# The states that the hook of each seal may answer with (Signature.State and Anchor.State of the verifier hooks); a sidecar that is there is never none.
$script:SignatureState = @('valid', 'valid-unpinned', 'external-unverified', 'invalid')
$script:AnchorState = @('valid', 'valid-unpinned', 'invalid', 'failed')
# A path that may be named in a message: plain characters only.
$script:SafePath = [regex]::new('\A[A-Za-z0-9._/-]{1,200}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
# The module result of evidence-bundle (Invoke-EvidenceBundle): the stage, the descriptor id, the finding ids, the category of the findings and the reasons that the module answers with.
$script:ModuleStage = 'score'
$script:ModuleId = 'evidence-bundle'
$script:ModuleVersion = '1.0.0'
$script:ModuleClass = 'evidence-exporter'
$script:ModuleMaturity = 'ga'
$script:ModuleScopeUnit = 'bundle'
$script:FindingWritten = 'evidence-bundle-written'
$script:FindingRefused = 'evidence-bundle-refused'
$script:FindingCategory = 'compliance'
$script:ReasonCustomerConfig = 'customer-config'
$script:ReasonEngineError = 'engine-error'
$script:ReasonWhatIf = 'whatif'

# What a stage result keeps, level by level: the members in the order of the stage-result contract, the members that are objects (Child) and the ones that are lists of objects (List). Everything else is dropped.
$script:Shape = @{
    result      = @{ Order = @('schemaVersion', 'stage', 'module', 'mode', 'required', 'startedAt', 'completedAt', 'durationMs', 'coverage', 'findings', 'measurements', 'evidence', 'cost'); Child = @{ module = 'module'; coverage = 'coverage'; evidence = 'evidence'; cost = 'cost' }; List = @{ findings = 'finding'; measurements = 'measurement' } }
    module      = @{ Order = @('id', 'version', 'class', 'maturity', 'sources'); Child = @{}; List = @{} }
    coverage    = @{ Order = @('state', 'reason', 'scope', 'fraction'); Child = @{ scope = 'scope' }; List = @{} }
    scope       = @{ Order = @('unit', 'total', 'inspected', 'skipped', 'timedOut', 'failed'); Child = @{}; List = @{} }
    finding     = @{ Order = @('id', 'severity', 'category', 'title', 'resourceRef', 'evidenceRef', 'remediation', 'confidence'); Child = @{}; List = @{} }
    measurement = @{ Order = @('name', 'value', 'unit', 'source', 'observedAt'); Child = @{}; List = @{} }
    evidence    = @{ Order = @('artifactPath', 'queryIds'); Child = @{}; List = @{} }
    cost        = @{ Order = @('estimatedUsd', 'measuredUsd', 'meteredUnits', 'unit'); Child = @{}; List = @{} }
    scan        = @{ Order = @('schemaVersion', 'engine', 'mode', 'required', 'startedAt', 'completedAt', 'durationMs', 'coverage', 'findings', 'evidence', 'cost'); Child = @{ engine = 'engine'; coverage = 'coverage'; evidence = 'evidence'; cost = 'legacyCost' }; List = @{ findings = 'finding' } }
    engine      = @{ Order = @('id', 'version', 'sources'); Child = @{}; List = @{} }
    legacyCost  = @{ Order = @('estimatedUsd', 'meteredUnits', 'unit'); Child = @{}; List = @{} }
}

function New-BundleError {
    # A typed terminating error: the FullyQualifiedErrorId is the name, the Reason word is in Exception.Data and in TargetObject. The message names the rule and never repeats a value.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message,
        [System.Exception]$Inner
    )

    $exception = if ($PSBoundParameters.ContainsKey('Inner')) { [System.InvalidOperationException]::new($Message, $Inner) } else { [System.InvalidOperationException]::new($Message) }
    $exception.Data['Reason'] = $Reason
    [System.Management.Automation.ErrorRecord]::new($exception, $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $Reason)
}

function Test-DateObject {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [datetime] -or $Value -is [datetimeoffset]
}

function ConvertTo-MemberMap {
    # The members of a dictionary or of an object as an ordinal map; $null for any other value.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, object]])]
    param([AllowNull()][object]$InputObject)

    $item = $InputObject
    if ($item -is [System.Management.Automation.PSObject] -and $item -isnot [System.Management.Automation.PSCustomObject]) { $item = $item.PSObject.BaseObject }
    if ($null -eq $item) { return $null }
    $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($item -is [System.Collections.IDictionary]) {
        foreach ($key in @($item.Keys)) {
            if ($key -isnot [string]) { return $null }
            $map[$key] = $item[$key]
        }
    }
    elseif ($item -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in @($item.PSObject.Properties)) { $map[$property.Name] = $property.Value }
    }
    else { return $null }
    $map
}

function Test-List {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IList] -and $Value -isnot [string]
}

function ConvertTo-EvidenceInstant {
    # The instant that a stage-result timestamp names, or $null when the text is none or names no real date (the fraction is cut or padded to the seven digits that the exact parse reads).
    [CmdletBinding()]
    [OutputType([System.Nullable[datetimeoffset]])]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string]) { return $null }
    $match = $script:InstantRule.Match($Text)
    if (-not $match.Success) { return $null }
    $fraction = $match.Groups['fraction'].Value
    $fraction = if ($fraction.Length -gt 7) { $fraction.Substring(0, 7) } else { $fraction.PadRight(7, '0') }
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParseExact($match.Groups['head'].Value + '.' + $fraction + $match.Groups['zone'].Value, "yyyy-MM-dd'T'HH:mm:ss.fffffffK", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed }
    $null
}

function ConvertTo-ProjectedObject {
    # Copies the members that the shape names, in the order of the shape, and leaves every other member out, at every level. A value that is not an object is returned as it is (the check refuses it). A
    # date object is refused: it has lost its text and its offset (read a result with Read-EvidenceJson).
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Source, [Parameter(Mandatory)][string]$Shape)

    $map = ConvertTo-MemberMap -InputObject $Source
    if ($null -eq $map) { return $Source }
    $table = $script:Shape[$Shape]
    $copy = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    foreach ($name in $table['Order']) {
        if (-not $map.ContainsKey($name)) { continue }
        $value = $map[$name]
        if (Test-DateObject -Value $value) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'datetime' -Message 'A stage result holds a date object where a timestamp text is expected: read the result with Read-EvidenceJson.') }
        if ($table['Child'].ContainsKey($name)) { $value = ConvertTo-ProjectedObject -Source $value -Shape $table['Child'][$name] }
        elseif ($table['List'].ContainsKey($name) -and (Test-List -Value $value)) {
            $items = [System.Collections.Generic.List[object]]::new()
            foreach ($element in $value) { $items.Add((ConvertTo-ProjectedObject -Source $element -Shape $table['List'][$name])) }
            $value = $items.ToArray()
        }
        $copy[$name] = $value
    }
    $copy
}

function ConvertTo-ProjectedResult {
    # One stage result into its projection: the members of the stage-result contract only, in a native result (a legacy scan result of schemaVersion 1.0 is adapted to the stage scan), checked for content and then for the stage-result contract. It
    # returns the projection and its canonical bytes (the bytes of the file that the bundle holds), so that nothing is serialized twice. The content is checked BEFORE the stage-result contract, whose own check refuses a string
    # that has the shape of a token with another error.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Result, [Parameter(Mandatory)][string]$Label)

    $map = ConvertTo-MemberMap -InputObject $Result
    if ($null -eq $map) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'result-type' -Message "The stage result ($Label) is not an object.") }
    $legacy = $map.ContainsKey('schemaVersion') -and $map['schemaVersion'] -is [string] -and [string]::Equals($map['schemaVersion'], $script:LegacyResultVersion, [System.StringComparison]::Ordinal)
    $projected = ConvertTo-ProjectedObject -Source $Result -Shape $(if ($legacy) { 'scan' } else { 'result' })
    if ($legacy) {
        Assert-EvidenceContent -InputObject $projected -Name $Label
        try { $native = ConvertTo-StageModuleResultFromScan -ScanResult $projected }
        catch {
            if ($_.FullyQualifiedErrorId -cne 'StageResultConversionRefused') { throw }
            throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'result-invalid' -Message "The stage result ($Label) does not satisfy the stage-result contract as a scan result.")
        }
        $projected = ConvertTo-ProjectedObject -Source $native -Shape 'result'
        $bytes = ConvertTo-CanonicalJson -InputObject $projected -AsBytes
        Assert-EvidenceContent -Bytes $bytes -Name "$Label.json"
        return [pscustomobject]@{ Result = $projected; Bytes = $bytes }
    }
    $bytes = ConvertTo-CanonicalJson -InputObject $projected -AsBytes
    Assert-EvidenceContent -Bytes $bytes -Name "$Label.json"
    if (-not (Test-StageModuleResult -Result $projected).Valid) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'result-invalid' -Message "The stage result ($Label) does not satisfy the stage-result contract.") }
    [pscustomobject]@{ Result = $projected; Bytes = $bytes }
}

function Get-ArtifactPathProblem {
    # The reason word that refuses an artifact path, or $null for a path that the bundle accepts: report.html, cloudevents.ndjson, results/<name>.json and oscal/<name>.json.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return 'empty' }
    if ($script:DriveRule.IsMatch($Path)) { return 'drive' }
    if ($Path.Contains('\')) { return 'backslash' }
    if ($Path.StartsWith('/', [System.StringComparison]::Ordinal)) { return 'absolute' }
    $segment = $Path.Split('/')
    if ($segment -ccontains '..') { return 'traversal' }
    foreach ($part in $segment) { if ($part.Length -eq 0 -or $part -ceq '.') { return 'segment' } }
    if (-not $script:CharacterRule.IsMatch($Path)) { return 'character' }
    foreach ($part in $segment) { if ($script:DeviceRule.IsMatch($part)) { return 'reserved-name' } }
    if ([System.IO.Path]::GetExtension($Path) -cnotin $script:AllowedExtension) { return 'extension' }
    if (-not $script:AllowedPathRule.IsMatch($Path)) { return 'not-allowed' }
    if (-not (Get-BundleSchema).ArtifactPath.IsMatch($Path)) { return 'pattern' }
    $null
}

function Assert-ArtifactPath {
    [CmdletBinding()]
    param([AllowNull()][string]$Path)

    $problem = Get-ArtifactPathProblem -Path $Path
    if ($null -ne $problem) {
        throw (New-BundleError -ErrorId 'EvidencePathRefused' -Reason $problem -Message "An artifact path is refused ($problem): the bundle holds report.html, cloudevents.ndjson, results/<name>.json and oscal/<name>.json.")
    }
}

function Get-BundleSchema {
    # The text of evidence-bundle.schema.json and the pattern of an artifact path, read once. A schema that is missing, unreadable or accepts an empty object makes every bundle refused (fail closed).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    if ($null -ne $script:Schema) { return $script:Schema }
    $unavailable = New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'schema-unavailable' -Message 'evidence-bundle.schema.json is missing, cannot be read or accepts an empty object.'
    try {
        $text = [System.IO.File]::ReadAllText($script:SchemaPath, [System.Text.UTF8Encoding]::new($false, $true))
        $document = Read-EvidenceJson -Json $text
        $pattern = [regex]::new([string]$document['$defs']['artifactPath']['pattern'], [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        $acceptsEmpty = [bool](Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue)
    }
    catch { throw $unavailable }
    if ($acceptsEmpty) { throw $unavailable }
    $script:Schema = [pscustomobject]@{ Text = $text; ArtifactPath = $pattern }
    $script:Schema
}

function Get-RunMember {
    # The members of a Run as an ordinal map, after the checks of its shape: an object, no member that RunMember does not name, every required member there, Results a list that is not empty, and the other
    # members of the type that they must have.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, object]])]
    param([AllowNull()][object]$Run)

    $map = ConvertTo-MemberMap -InputObject $Run
    if ($null -eq $map) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'run-type' -Message 'The Run is not an object or a dictionary.') }
    foreach ($key in $map.Keys) {
        if ($key -cnotin $script:RunMember) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'run-member' -Message 'The Run has a member that is not one of its members.') }
    }
    foreach ($name in $script:RunRequired) {
        if (-not $map.ContainsKey($name)) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'run-missing' -Message "The Run has no member $name.") }
    }
    if (-not (Test-List -Value $map['Results'])) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'run-member-type' -Message 'Results is not a list.') }
    if (@($map['Results']).Count -eq 0) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'no-results' -Message 'The Run has no result: an empty run is never written as a bundle.') }
    foreach ($name in 'Id', 'CellType', 'StartedAt', 'CompletedAt', 'ManifestName') {
        if (Test-DateObject -Value $map[$name]) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'datetime' -Message "$name is a date object: give the timestamp text of the result.") }
        if ($map[$name] -isnot [string]) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'run-member-type' -Message "$name is not a string.") }
    }
    foreach ($name in 'Measured', 'Score', 'Export') {
        if ($map.ContainsKey($name) -and $null -ne $map[$name] -and $null -eq (ConvertTo-MemberMap -InputObject $map[$name])) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'run-member-type' -Message "$name is not an object or a dictionary.") }
    }
    foreach ($name in 'Mappings', 'Artifacts') {
        if ($map.ContainsKey($name) -and $null -ne $map[$name] -and -not (Test-List -Value $map[$name])) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'run-member-type' -Message "$name is not a list.") }
    }
    $started = ConvertTo-EvidenceInstant -Text $map['StartedAt']
    $completed = ConvertTo-EvidenceInstant -Text $map['CompletedAt']
    if ($null -ne $started -and $null -ne $completed -and $started -gt $completed) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'time-order' -Message 'StartedAt is after CompletedAt.') }
    $map
}

function Get-ResultEntry {
    # The projected results of a Run as files of the bundle (results/<stage>-<module id>.json), by the order of the stage enum and then by the module id (ordinal). A stage and a module id come once.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Result)

    $entry = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $index = 0
    foreach ($item in $Result) {
        $built = ConvertTo-ProjectedResult -Result $item -Label "results/$index"
        $index++
        $projected = $built.Result
        $stage = [string]$projected['stage']
        $id = [string]$projected['module']['id']
        if (-not $seen.Add("$stage/$id")) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'duplicate-result' -Message 'Two results name one stage and one module id.') }
        $path = "results/$stage-$id.json"
        Assert-ArtifactPath -Path $path
        $entry.Add([pscustomobject]@{ Path = $path; Bytes = $built.Bytes; Sha256 = (Get-EvidenceHash -Bytes $built.Bytes); Stage = $stage; StageIndex = [array]::IndexOf($script:StageOrder, $stage); Id = $id; Result = $projected })
    }
    $entry.Sort([System.Comparison[object]] {
            param($left, $right)
            if ($left.StageIndex -ne $right.StageIndex) { return $left.StageIndex.CompareTo($right.StageIndex) }
            [string]::CompareOrdinal($left.Id, $right.Id)
        })
    $entry.ToArray()
}

function Get-ArtifactEntry {
    # The artifacts that the Run lists, read from their SourcePath: the path is checked, the file must exist and the content is guarded. The size of the file is checked against the limit of a whole bundle before the
    # file is read, and the running total after each file.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Artifact, [Parameter(Mandatory)][long]$BytesSoFar)

    $entry = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Artifact) { return $entry.ToArray() }
    $total = $BytesSoFar
    foreach ($item in $Artifact) {
        $map = ConvertTo-MemberMap -InputObject $item
        if ($null -eq $map) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'artifact-member' -Message 'An artifact is not an object or a dictionary.') }
        foreach ($key in $map.Keys) {
            if ($key -cnotin $script:ArtifactMember) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'artifact-member' -Message 'An artifact has a member that is not Path or SourcePath.') }
        }
        foreach ($name in $script:ArtifactMember) {
            if (-not $map.ContainsKey($name) -or $map[$name] -isnot [string]) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'artifact-member' -Message "An artifact has no string $name.") }
        }
        $path = [string]$map['Path']
        Assert-ArtifactPath -Path $path
        $source = [string]$map['SourcePath']
        if (-not [System.IO.Path]::IsPathRooted($source) -or -not [System.IO.File]::Exists($source)) {
            throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'artifact-source' -Message 'The SourcePath of an artifact is not the absolute path of an existing file.')
        }
        Assert-EvidenceContent -TotalBytes ([System.IO.FileInfo]::new($source).Length)
        $bytes = [System.IO.File]::ReadAllBytes($source)
        Assert-EvidenceContent -Bytes $bytes -Name $path
        $total += $bytes.Length
        Assert-EvidenceContent -TotalBytes $total
        $entry.Add([pscustomobject]@{ Path = $path; Bytes = $bytes; Sha256 = (Get-EvidenceHash -Bytes $bytes) })
    }
    $entry.ToArray()
}

function Get-BundleDocument {
    # The manifest bundle.json as an ordered dictionary, from the members of the Run and the entries of the files. artifacts[] is sorted by ordinal path and holds each file of the bundle but bundle.json.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, object]]$Member,
        [Parameter(Mandatory)][object[]]$ResultEntry,
        [Parameter(Mandatory)][object[]]$FileEntry
    )

    $measurement = [System.Collections.Generic.List[object]]::new()
    $coverage = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $ResultEntry) {
        $result = $entry.Result
        foreach ($row in $result['measurements']) {
            $measurement.Add([ordered]@{ module = $entry.Id; name = $row['name']; value = $row['value']; unit = $row['unit']; source = $row['source']; observedAt = $row['observedAt'] })
        }
        $line = [ordered]@{ id = $entry.Id; stage = $entry.Stage; state = $result['coverage']['state']; fraction = $result['coverage']['fraction'] }
        if ($result['coverage'].Contains('reason')) { $line['reason'] = $result['coverage']['reason'] }
        $coverage.Add($line)
    }
    $file = [System.Collections.Generic.List[object]]::new($FileEntry)
    $file.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal($left.Path, $right.Path) })
    $artifact = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $file) { $artifact.Add([ordered]@{ path = $entry.Path; sha256 = $entry.Sha256; bytes = [long]$entry.Bytes.Length }) }

    $export = if ($Member.ContainsKey('Export') -and $null -ne $Member['Export']) { $Member['Export'] }
    else { [ordered]@{ state = 'missing'; checkedAt = $Member['CompletedAt']; channel = 'none'; tables = [object[]]@(); reason = $script:MissingExportReason } }
    $mappings = [object[]]@()
    if ($Member.ContainsKey('Mappings') -and $null -ne $Member['Mappings']) { $mappings = [object[]]@($Member['Mappings']) }

    $bundle = [ordered]@{
        schemaVersion = $script:BundleSchemaVersion
        run           = [ordered]@{ id = $Member['Id']; cellType = $Member['CellType']; startedAt = $Member['StartedAt']; completedAt = $Member['CompletedAt']; manifestName = $Member['ManifestName'] }
        measurements  = $measurement.ToArray()
        coverage      = [ordered]@{ modules = $coverage.ToArray() }
        mappings      = $mappings
        export        = $export
        artifacts     = $artifact.ToArray()
        integrity     = [ordered]@{ algorithm = 'SHA-256' }
    }
    foreach ($pair in @(@('measured', 'Measured'), @('score', 'Score'))) {
        if ($Member.ContainsKey($pair[1]) -and $null -ne $Member[$pair[1]]) { $bundle[$pair[0]] = $Member[$pair[1]] }
    }
    $bundle
}

function Test-DirectoryEmpty {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)

    $enumerator = [System.IO.Directory]::EnumerateFileSystemEntries($Path).GetEnumerator()
    try { -not $enumerator.MoveNext() }
    finally { $enumerator.Dispose() }
}

function Initialize-EvidenceDirectory {
    # Creates a directory and the ancestors that are missing, and records each directory that it created, from the top down.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Created)

    $missing = [System.Collections.Generic.List[string]]::new()
    $cursor = $Path
    while (-not [string]::IsNullOrEmpty($cursor) -and -not [System.IO.Directory]::Exists($cursor)) {
        $missing.Add($cursor)
        $cursor = [System.IO.Path]::GetDirectoryName($cursor)
    }
    for ($index = $missing.Count - 1; $index -ge 0; $index--) {
        [void][System.IO.Directory]::CreateDirectory($missing[$index])
        $Created.Add($missing[$index])
    }
}

function Write-EvidenceFile {
    # Creates one file that does not exist yet (FileMode CreateNew: it never overwrites) and writes the bytes. The parent directory must exist.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)

    $stream = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $stream.Write($Bytes, 0, $Bytes.Length) }
    finally { $stream.Dispose() }
}

function Undo-EvidenceWrite {
    # Removes what one call wrote, best effort and only what it created: the files (last first) and then the directories that it created (when they are empty).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$File,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Directory
    )

    for ($index = $File.Count - 1; $index -ge 0; $index--) {
        try { if ([System.IO.File]::Exists($File[$index])) { [System.IO.File]::Delete($File[$index]) } }
        catch { Write-Verbose 'A file that was written could not be removed.' }
    }
    for ($index = $Directory.Count - 1; $index -ge 0; $index--) {
        try { if ([System.IO.Directory]::Exists($Directory[$index])) { [System.IO.Directory]::Delete($Directory[$index], $false) } }
        catch { Write-Verbose 'A directory that was created could not be removed.' }
    }
}

function Write-BundleTree {
    # Writes the files of a bundle under the output directory in the order given (bundle.json last). Any failure removes what this call wrote and raises EvidenceBundleWriteFailed.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$OutDir, [Parameter(Mandatory)][object[]]$File)

    $files = [System.Collections.Generic.List[string]]::new()
    $directories = [System.Collections.Generic.List[string]]::new()
    try {
        Initialize-EvidenceDirectory -Path $OutDir -Created $directories
        foreach ($item in $File) {
            $target = Join-BundlePath -Directory $OutDir -Relative $item.Path
            Initialize-EvidenceDirectory -Path ([System.IO.Path]::GetDirectoryName($target)) -Created $directories
            $files.Add($target)
            Write-EvidenceFile -Path $target -Bytes $item.Bytes
        }
    }
    catch {
        $failure = $_
        Undo-EvidenceWrite -File $files -Directory $directories
        throw (New-BundleError -ErrorId 'EvidenceBundleWriteFailed' -Reason 'write' -Message 'A file of the bundle could not be written; the files that this call had written were removed.' -Inner $failure.Exception)
    }
}

function ConvertTo-EvidenceResult {
    <#
    .SYNOPSIS
        Projects one stage result into the bundle: the members of the stage-result contract are copied, at every level, and nothing else.

    .DESCRIPTION
        Takes a native stage-module result (schemaVersion 2.0) or a legacy scan result of the scan specification (schemaVersion 1.0, which becomes a native result of the stage scan, with no measurement and no scores), as a
        custom object or as a dictionary (what Read-EvidenceJson gives). Every member that the stage-result contract does not name is dropped, at every level, and never copied. What is kept is then checked: Assert-EvidenceContent
        (no canary, no string over 2,048 characters: EvidenceContentRejected) and Test-StageModuleResult. The result is an ordered dictionary that canonicalizes without an error. A value that is no object
        is refused with EvidenceBundleInvalid (result-type), a result that is not valid with EvidenceBundleInvalid (result-invalid) and a date object where a timestamp text is expected with EvidenceBundleInvalid
        (datetime): a date has lost its text and its offset, so read a result with Read-EvidenceJson. The input is not changed.

    .PARAMETER Result
        The stage result.

    .EXAMPLE
        ConvertTo-EvidenceResult -Result (Read-EvidenceJson -Path .\stage-2-result.json).moduleResults[0]
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][AllowNull()][object]$Result)

    (ConvertTo-ProjectedResult -Result $Result -Label 'result').Result
}

function New-EvidenceBundle {
    <#
    .SYNOPSIS
        Writes the evidence bundle of one drill: the projected results, the listed artifacts and bundle.json, which comes last.

    .DESCRIPTION
        -Run is the Run, an ordered dictionary or an object with the members Id, CellType, StartedAt, CompletedAt, ManifestName, Results (the stage-module results, by stage and then module id: the
        writer sorts them), Measured and Score (the content of measured-recovery.json and of score-v2-result.json, or none), Export (the export state, or none: a bundle without one holds the state missing),
        Mappings (a list of mapping objects) and Artifacts (a list of { Path, SourcePath }: the bundle-relative path and the absolute path of the file to copy). A member that is not named here is refused.
        Everything is read, projected, guarded and checked before the first file is written: ConvertTo-EvidenceResult for each result, the path rule for each artifact (report.html, cloudevents.ndjson,
        results/<name>.json and oscal/<name>.json), Assert-EvidenceContent for each artifact and for the bundle, and evidence-bundle.schema.json for bundle.json. Each result is written as results/<stage>-<module id>.json
        in the canonical bytes of its projection. bundle.json is the canonical bytes of the manifest, written last; its hash is the SHA-256 of those exact bytes. The bundle holds no signature and no ledger reference.

        -OutDir must not exist or must be empty: a directory that holds anything is refused (EvidenceOutDirNotEmpty) and never written into, and a file is never overwritten. A write that fails removes what this call
        wrote (EvidenceBundleWriteFailed). Under -WhatIf nothing is written and nothing is returned, but a Run that is not valid is still refused. It reads no clock: the timestamps are the Run's.

        Returns { bundlePath, bundleSha256, artifactCount, bytes }: the path of bundle.json, the lowercase SHA-256 of its bytes, the number of artifacts that it lists and its size in bytes.

    .PARAMETER Run
        The Run.

    .PARAMETER OutDir
        The directory to write the bundle into (created with its parents when it does not exist).

    .EXAMPLE
        New-EvidenceBundle -Run (Get-EvidenceRun -ArtifactsDir $dir -Context $context) -OutDir (Join-Path $dir 'evidence/bundle')
    #>
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][object]$Run,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutDir
    )

    $member = Get-RunMember -Run $Run
    $resultEntry = @(Get-ResultEntry -Result @($member['Results']))
    $resultBytes = [long]0
    foreach ($entry in $resultEntry) { $resultBytes += $entry.Bytes.Length }
    Assert-EvidenceContent -TotalBytes $resultBytes
    $artifactEntry = @(Get-ArtifactEntry -Artifact $(if ($member.ContainsKey('Artifacts')) { $member['Artifacts'] } else { $null }) -BytesSoFar $resultBytes)
    $fileEntry = @($resultEntry) + @($artifactEntry)
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $fileEntry) {
        if (-not $seen.Add($entry.Path)) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'duplicate-artifact' -Message 'Two files of the bundle have one path.') }
    }

    $bundle = Get-BundleDocument -Member $member -ResultEntry $resultEntry -FileEntry $fileEntry
    Assert-EvidenceContent -InputObject $bundle -Name 'bundle.json'
    $bundleBytes = ConvertTo-CanonicalJson -InputObject $bundle -AsBytes
    $schema = Get-BundleSchema
    if (-not [bool](Test-Json -Json ([System.Text.UTF8Encoding]::new($false).GetString($bundleBytes)) -Schema $schema.Text -ErrorAction SilentlyContinue)) {
        throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'schema' -Message 'bundle.json does not satisfy evidence-bundle.schema.json.')
    }
    $total = $resultBytes + $bundleBytes.Length
    foreach ($entry in $artifactEntry) { $total += $entry.Bytes.Length }
    Assert-EvidenceContent -TotalBytes $total

    $target = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutDir)
    if ([System.IO.File]::Exists($target)) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'out-dir' -Message 'The output path is a file.') }
    if ([System.IO.Directory]::Exists($target) -and -not (Test-DirectoryEmpty -Path $target)) {
        throw (New-BundleError -ErrorId 'EvidenceOutDirNotEmpty' -Reason 'not-empty' -Message 'The output directory already holds files: a bundle is never written into it and nothing is overwritten.')
    }
    if (-not $PSCmdlet.ShouldProcess($target, 'Write the evidence bundle')) { return }

    $bundleEntry = [pscustomobject]@{ Path = [string](Get-EvidencePath -Name BundleFile); Bytes = $bundleBytes }
    Write-BundleTree -OutDir $target -File (@($fileEntry) + @($bundleEntry))
    [pscustomobject][ordered]@{
        bundlePath    = [System.IO.Path]::Combine($target, $bundleEntry.Path)
        bundleSha256  = Get-EvidenceHash -Bytes $bundleBytes
        artifactCount = [int]@($fileEntry).Count
        bytes         = [long]$bundleBytes.Length
    }
}

function Read-RunFile {
    # One JSON file of the run, read with the date-safe reader. A file that cannot be read as JSON is a refusal with the reason of the place that it was read for.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Reason)

    try { Read-EvidenceJson -Path $Path }
    catch { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason $Reason -Message "A file of the run cannot be read as JSON ($Reason)." -Inner $_.Exception) }
}

function Read-StageRecordResult {
    # The results of every stage record in the artifacts folder (stage-*-result.json, in the order of the file names): the items of moduleResults and of engines. A record with neither contributes nothing.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.List[object]])]
    param([Parameter(Mandatory)][string]$Root)

    $name = [string[]]@([System.IO.Directory]::EnumerateFiles($Root, 'stage-*-result.json') | ForEach-Object { [System.IO.Path]::GetFileName($_) } | Where-Object { $script:StageRecordName.IsMatch($_) })
    [System.Array]::Sort($name, [System.StringComparer]::Ordinal)
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($file in $name) {
        $map = ConvertTo-MemberMap -InputObject (Read-RunFile -Path ([System.IO.Path]::Combine($Root, $file)) -Reason 'stage-record')
        if ($null -eq $map) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'stage-record' -Message "A stage record ($file) is not a JSON object.") }
        foreach ($list in 'moduleResults', 'engines') {
            if (-not $map.ContainsKey($list)) { continue }
            if (-not (Test-List -Value $map[$list])) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'stage-record' -Message "A stage record ($file) has a $list member that is not a list.") }
            foreach ($item in $map[$list]) { $result.Add($item) }
        }
    }
    , $result
}

function Get-ResultTime {
    # The earliest startedAt and the latest completedAt of the results, compared as instants and kept as the text that the result wrote; $null for each when no result gives one.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Result)

    $earliest = $null
    $latest = $null
    foreach ($item in $Result) {
        $map = ConvertTo-MemberMap -InputObject $item
        if ($null -eq $map) { continue }
        $started = if ($map.ContainsKey('startedAt')) { ConvertTo-EvidenceInstant -Text $map['startedAt'] } else { $null }
        $completed = if ($map.ContainsKey('completedAt')) { ConvertTo-EvidenceInstant -Text $map['completedAt'] } else { $null }
        if ($null -ne $started -and ($null -eq $earliest -or $started -lt $earliest.Instant)) { $earliest = [pscustomobject]@{ Instant = $started; Text = $map['startedAt'] } }
        if ($null -ne $completed -and ($null -eq $latest -or $completed -gt $latest.Instant)) { $latest = [pscustomobject]@{ Instant = $completed; Text = $map['completedAt'] } }
    }
    [pscustomobject]@{ StartedAt = $(if ($null -ne $earliest) { $earliest.Text } else { $null }); CompletedAt = $(if ($null -ne $latest) { $latest.Text } else { $null }) }
}

function Get-WorkArtifact {
    # The files of the work directory that a bundle may hold, as { Path, SourcePath }, in ordinal order of the path: report.html, cloudevents.ndjson and every .json file of oscal/. The OTLP file is never one.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$Work)

    $artifact = [System.Collections.Generic.List[object]]::new()
    foreach ($name in 'ReportFile', 'CloudEventsFile') {
        $source = Get-EvidencePath -Name $name -BaseDirectory $Work
        if ([System.IO.File]::Exists($source)) { $artifact.Add([ordered]@{ Path = [string](Get-EvidencePath -Name $name); SourcePath = $source }) }
    }
    $oscal = Get-EvidencePath -Name OscalDirectory -BaseDirectory $Work
    if ([System.IO.Directory]::Exists($oscal)) {
        foreach ($source in [System.IO.Directory]::EnumerateFiles($oscal, '*.json')) {
            $artifact.Add([ordered]@{ Path = ([string](Get-EvidencePath -Name OscalDirectory) + '/' + [System.IO.Path]::GetFileName($source)); SourcePath = $source })
        }
    }
    $artifact.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal($left['Path'], $right['Path']) })
    $artifact.ToArray()
}

function Get-EvidenceRun {
    <#
    .SYNOPSIS
        Builds the Run of New-EvidenceBundle from the files of an artifacts folder. It only reads.

    .DESCRIPTION
        The default Run of the evidence-bundle module (another producer may replace it with a Run of its own: New-EvidenceBundle takes any Run). Results are the items of moduleResults[] of every stage-*-result.json in the
        folder (the protect record included) and of engines[] (a the scan specification result, which the writer reads as the stage scan), in the order of the file names; a record with neither contributes nothing, and a record
        that cannot be read, or whose moduleResults or engines is no list, is refused (EvidenceBundleInvalid, stage-record). StartedAt is the earliest startedAt and CompletedAt the latest completedAt of the results,
        compared as instants and written as the result wrote them; both are null when there is no result. Export is evidence/work/export-state.json and Mappings is evidence/work/compliance-mapping.json (a list of mappings,
        or one mapping object as a list of one) when they exist, null and an empty list otherwise. Artifacts are the files of evidence/work that a bundle may hold: report.html, cloudevents.ndjson and every .json
        file of oscal/ (never otel/spans.json). Measured and Score are measured-recovery.json and score-v2-result.json of the folder when they exist and null otherwise. Id and CellType come from the context
        (RunId and CellType); ManifestName is Manifest.metadata.name of the context, else the base name of -ManifestPath, else unnamed.

    .PARAMETER ArtifactsDir
        The artifacts folder of the run.

    .PARAMETER Context
        The stage context (New-StageContext): RunId, CellType and Manifest are read.

    .PARAMETER ManifestPath
        The path of the manifest file, for the name of a manifest that has no metadata.name.

    .EXAMPLE
        Get-EvidenceRun -ArtifactsDir $context.ArtifactsDir -Context $context
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ArtifactsDir,
        [Parameter(Mandatory)][ValidateNotNull()][pscustomobject]$Context,
        [string]$ManifestPath
    )

    $root = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ArtifactsDir)
    if (-not [System.IO.Directory]::Exists($root)) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'artifacts-dir' -Message 'The artifacts folder does not exist.') }
    $contextMap = ConvertTo-MemberMap -InputObject $Context
    foreach ($name in 'RunId', 'CellType') {
        if (-not $contextMap.ContainsKey($name) -or $contextMap[$name] -isnot [string]) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'context' -Message "The context has no string $name.") }
    }
    $manifestName = $null
    $manifest = if ($contextMap.ContainsKey('Manifest')) { ConvertTo-MemberMap -InputObject $contextMap['Manifest'] } else { $null }
    $metadata = if ($null -ne $manifest -and $manifest.ContainsKey('metadata')) { ConvertTo-MemberMap -InputObject $manifest['metadata'] } else { $null }
    if ($null -ne $metadata -and $metadata.ContainsKey('name') -and $metadata['name'] -is [string] -and $metadata['name'].Length -gt 0) { $manifestName = $metadata['name'] }
    if ($null -eq $manifestName -and -not [string]::IsNullOrEmpty($ManifestPath)) {
        $base = [System.IO.Path]::GetFileNameWithoutExtension($ManifestPath)
        if ($base.Length -gt 0) { $manifestName = $base }
    }
    if ($null -eq $manifestName) { $manifestName = $script:DefaultManifestName }

    $result = Read-StageRecordResult -Root $root
    $time = Get-ResultTime -Result $result
    $work = Get-EvidencePath -Name WorkDirectory -BaseDirectory $root
    $export = $null
    $mappings = [object[]]@()
    $artifacts = [object[]]@()
    if ([System.IO.Directory]::Exists($work)) {
        $exportPath = Get-EvidencePath -Name ExportState -BaseDirectory $work
        if ([System.IO.File]::Exists($exportPath)) {
            $export = Read-RunFile -Path $exportPath -Reason 'export-state'
            if ($null -eq (ConvertTo-MemberMap -InputObject $export)) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'export-state' -Message 'The export state is not a JSON object.') }
        }
        $mappingPath = Get-EvidencePath -Name ComplianceMapping -BaseDirectory $work
        if ([System.IO.File]::Exists($mappingPath)) {
            $read = Read-RunFile -Path $mappingPath -Reason 'mappings'
            if (Test-List -Value $read) { $mappings = [object[]]@($read) }
            elseif ($null -ne (ConvertTo-MemberMap -InputObject $read)) { $mappings = [object[]]@($read) }
            else { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'mappings' -Message 'The compliance mapping file is neither a list of mappings nor a mapping object.') }
        }
        $artifacts = @(Get-WorkArtifact -Work $work)
    }
    $measured = $null
    $measuredPath = [System.IO.Path]::Combine($root, $script:MeasuredFile)
    if ([System.IO.File]::Exists($measuredPath)) {
        $measured = Read-RunFile -Path $measuredPath -Reason 'measured'
        if ($null -eq (ConvertTo-MemberMap -InputObject $measured)) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'measured' -Message "$script:MeasuredFile is not a JSON object.") }
    }
    $score = $null
    $scorePath = [System.IO.Path]::Combine($root, $script:ScoreFile)
    if ([System.IO.File]::Exists($scorePath)) {
        $score = Read-RunFile -Path $scorePath -Reason 'score'
        if ($null -eq (ConvertTo-MemberMap -InputObject $score)) { throw (New-BundleError -ErrorId 'EvidenceBundleInvalid' -Reason 'score' -Message "$script:ScoreFile is not a JSON object.") }
    }

    $run = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    $run['Id'] = $contextMap['RunId']
    $run['CellType'] = $contextMap['CellType']
    $run['StartedAt'] = $time.StartedAt
    $run['CompletedAt'] = $time.CompletedAt
    $run['ManifestName'] = $manifestName
    $run['Results'] = $result.ToArray()
    $run['Measured'] = $measured
    $run['Score'] = $score
    $run['Export'] = $export
    $run['Mappings'] = $mappings
    $run['Artifacts'] = $artifacts
    $run
}

function Join-BundlePath {
    # The local path of a bundle-relative path (forward slashes) under a directory.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$Relative)

    [System.IO.Path]::Combine($Directory, $Relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar))
}

function ConvertTo-StateRecord {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$State, [Parameter(Mandatory)][AllowEmptyString()][string]$Detail)

    [pscustomobject][ordered]@{ State = $State; Detail = $Detail }
}

function ConvertTo-IntegrityRecord {
    # An integrity verdict with the export word that goes with it. A failure names the first path that failed and the reason word: never a hash, never a value.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('valid', 'invalid', IgnoreCase = $false)][string]$State,
        [Parameter(Mandatory)][string]$Detail,
        [Parameter(Mandatory)][string]$Export
    )

    [pscustomobject][ordered]@{ State = $State; Detail = $Detail; Export = $Export }
}

function Test-BundleIntegrity {
    # What a bundle directory is, read and never written: bundle.json is JSON, satisfies the schema and is its own canonical bytes; every artifact that it lists is there with the listed size and SHA-256, in ordinal
    # order and once; and no other file is in the directory outside seal/. The first failure ends the check. Nothing here throws for a bundle that is not valid.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Directory)

    $manifestName = [string](Get-EvidencePath -Name BundleFile)
    $manifestPath = Join-BundlePath -Directory $Directory -Relative $manifestName
    if (-not [System.IO.File]::Exists($manifestPath)) { return (ConvertTo-IntegrityRecord -State invalid -Detail "${manifestName}: missing" -Export 'unknown') }
    try { Assert-EvidenceContent -TotalBytes ([System.IO.FileInfo]::new($manifestPath).Length) }
    catch { return (ConvertTo-IntegrityRecord -State invalid -Detail "${manifestName}: too-large" -Export 'unknown') }
    $bytes = [System.IO.File]::ReadAllBytes($manifestPath)
    try {
        $text = $script:Utf8Strict.GetString($bytes)
        $bundle = Read-EvidenceJson -Json $text
    }
    catch { return (ConvertTo-IntegrityRecord -State invalid -Detail "${manifestName}: json-invalid" -Export 'unknown') }
    if (-not [bool](Test-Json -Json $text -Schema (Get-BundleSchema).Text -ErrorAction SilentlyContinue)) { return (ConvertTo-IntegrityRecord -State invalid -Detail "${manifestName}: schema" -Export 'unknown') }
    $export = [string]$bundle['export']['state']
    if (-not [System.Linq.Enumerable]::SequenceEqual([byte[]]$bytes, [byte[]](ConvertTo-CanonicalJson -InputObject $bundle -AsBytes))) {
        return (ConvertTo-IntegrityRecord -State invalid -Detail "${manifestName}: not-canonical" -Export $export)
    }

    $listed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $previous = $null
    foreach ($artifact in $bundle['artifacts']) {
        $path = [string]$artifact['path']
        if ($null -ne $previous -and [string]::CompareOrdinal($previous, $path) -ge 0) { return (ConvertTo-IntegrityRecord -State invalid -Detail "${manifestName}: artifact-order" -Export $export) }
        $previous = $path
        [void]$listed.Add($path)
        $file = Join-BundlePath -Directory $Directory -Relative $path
        if (-not [System.IO.File]::Exists($file)) { return (ConvertTo-IntegrityRecord -State invalid -Detail "${path}: missing" -Export $export) }
        if ([System.IO.FileInfo]::new($file).Length -ne [long]$artifact['bytes']) { return (ConvertTo-IntegrityRecord -State invalid -Detail "${path}: size-mismatch" -Export $export) }
        if ((Get-EvidenceHash -Path $file) -cne [string]$artifact['sha256']) { return (ConvertTo-IntegrityRecord -State invalid -Detail "${path}: hash-mismatch" -Export $export) }
    }

    $sealPrefix = [string](Get-EvidencePath -Name SealDirectory) + '/'
    $unlisted = [System.Collections.Generic.List[string]]::new()
    foreach ($file in [System.IO.Directory]::EnumerateFiles($Directory, '*', [System.IO.SearchOption]::AllDirectories)) {
        $relative = $file.Substring($Directory.Length).TrimStart('\', '/').Replace('\', '/')
        if ($relative -ceq $manifestName -or $relative.StartsWith($sealPrefix, [System.StringComparison]::Ordinal) -or $listed.Contains($relative)) { continue }
        $unlisted.Add($relative)
    }
    if ($unlisted.Count -gt 0) {
        $first = [string[]]$unlisted.ToArray()
        [System.Array]::Sort($first, [System.StringComparer]::Ordinal)
        $name = if ($script:SafePath.IsMatch($first[0])) { $first[0] } else { 'file' }
        return (ConvertTo-IntegrityRecord -State invalid -Detail "${name}: unlisted" -Export $export)
    }
    ConvertTo-IntegrityRecord -State valid -Detail "$manifestName and $($listed.Count) artifacts verified" -Export $export
}

function Get-HookCommand {
    # The command of a verifier hook: one that is already loaded, else the module of that name in the folder of this module when its file exists (a plain import), else $null.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.CommandInfo])]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$ModuleFile)

    $command = @(Get-Command -Name $Name -CommandType Function, Cmdlet -ErrorAction SilentlyContinue)
    if ($command.Count -gt 0) { return $command[0] }
    $file = [System.IO.Path]::Combine($script:HookDirectory, $ModuleFile)
    if (-not [System.IO.File]::Exists($file)) { return $null }
    try { Import-Module -Name $file -ErrorAction Stop }
    catch { return $null }
    $command = @(Get-Command -Name $Name -CommandType Function, Cmdlet -ErrorAction SilentlyContinue)
    if ($command.Count -gt 0) { return $command[0] }
    $null
}

function Invoke-SealHook {
    # One seal of a bundle that has a sidecar: the verdict of the hook, passed through when it is { State, Detail } with a State that the seal knows; invalid with the detail verifier-missing when no verifier can
    # be found, and invalid with the detail verifier-failed when the hook throws or answers something else (the message of an exception is never repeated).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ModuleFile,
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$PinName,
        [AllowEmptyString()][string]$PinValue,
        [Parameter(Mandatory)][string[]]$Allowed
    )

    $command = Get-HookCommand -Name $Name -ModuleFile $ModuleFile
    if ($null -eq $command) { return (ConvertTo-StateRecord -State 'invalid' -Detail 'verifier-missing') }
    $argument = @{ BundleDir = $Directory }
    if (-not [string]::IsNullOrEmpty($PinValue)) { $argument[$PinName] = $PinValue }
    try { $answer = & $command @argument }
    catch { return (ConvertTo-StateRecord -State 'invalid' -Detail 'verifier-failed') }
    $map = ConvertTo-MemberMap -InputObject $answer
    if ($null -eq $map -or -not $map.ContainsKey('State') -or $map['State'] -isnot [string] -or $map['State'] -cnotin $Allowed) { return (ConvertTo-StateRecord -State 'invalid' -Detail 'verifier-failed') }
    $detail = if ($map.ContainsKey('Detail') -and $map['Detail'] -is [string]) { $map['Detail'] } else { '' }
    ConvertTo-StateRecord -State $map['State'] -Detail $detail
}

function Test-EvidenceBundle {
    <#
    .SYNOPSIS
        Verifies an evidence bundle: its integrity, and the two seals that sit beside it. It only reads.

    .DESCRIPTION
        -Path is the bundle directory or its bundle.json. Returns { Valid, Integrity, Signature, Anchor, Export }.
        Integrity is { State valid or invalid, Detail }: bundle.json must be JSON, satisfy evidence-bundle.schema.json and be its own canonical bytes; every artifact that it lists must be there with the listed size
        and SHA-256, in ordinal order and once; and no file may be in the directory that bundle.json does not list, outside seal/ (a default of this module). A failure names the first path that failed and a reason
        word (missing, json-invalid, schema, not-canonical, artifact-order, size-mismatch, hash-mismatch, unlisted), never a hash or a value.
        Signature and Anchor are { State, Detail } and come from two verifier hooks, found by name: Test-ReportSignature -BundleDir [-PinnedThumbprint] (ReportSigner.psm1) for
        seal/signature.json and Test-LedgerAnchor -BundleDir [-ServiceCertificatePem] (LedgerAnchor.psm1) for seal/ledger.json. A hook is a command that is already loaded, else the module of that name
        that this module imports from its own folder when the file exists. No sidecar gives none (and no hook is called); a sidecar and no verifier gives invalid with the detail verifier-missing, never a pass;
        a hook that throws or answers something that is not { State, Detail } with a State that the seal knows gives invalid with the detail verifier-failed. Signature.State is valid, valid-unpinned,
        external-unverified or invalid; Anchor.State is valid, valid-unpinned, invalid or failed (a pending sidecar reads failed with the detail pending): the hook says so, this module passes it through.
        Export is the state word of the export that bundle.json embeds (verified or missing), and unknown when bundle.json cannot be read.
        Valid is false for an invalid integrity and for a present sidecar that is invalid. -RequireSigned and -RequireAnchored also need the seal to be valid or valid-unpinned.
        It never throws for a bundle that is not valid.

    .PARAMETER Path
        The bundle directory or the path of its bundle.json.

    .PARAMETER PinnedKeyThumbprint
        Passed to Test-ReportSignature as -PinnedThumbprint, when given.

    .PARAMETER LedgerServiceCertificatePem
        Passed to Test-LedgerAnchor as -ServiceCertificatePem, when given.

    .PARAMETER RequireSigned
        The signature must be valid or valid-unpinned.

    .PARAMETER RequireAnchored
        The anchor must be valid or valid-unpinned.

    .EXAMPLE
        Test-EvidenceBundle -Path .\evidence\bundle -RequireSigned
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [ValidateNotNullOrEmpty()][string]$PinnedKeyThumbprint,
        [ValidateNotNullOrEmpty()][string]$LedgerServiceCertificatePem,
        [switch]$RequireSigned,
        [switch]$RequireAnchored
    )

    $manifestName = [string](Get-EvidencePath -Name BundleFile)
    $full = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
    $directory = $null
    $integrity = $null
    if ([System.IO.Directory]::Exists($full)) { $directory = [System.IO.Path]::TrimEndingDirectorySeparator($full) }
    elseif ([System.IO.File]::Exists($full)) {
        if ([System.IO.Path]::GetFileName($full) -ceq $manifestName) { $directory = [System.IO.Path]::GetDirectoryName($full) }
        else { $integrity = ConvertTo-IntegrityRecord -State invalid -Detail "${manifestName}: not-a-bundle" -Export 'unknown' }
    }
    else { $integrity = ConvertTo-IntegrityRecord -State invalid -Detail "${manifestName}: missing" -Export 'unknown' }

    $signature = ConvertTo-StateRecord -State 'none' -Detail 'no-sidecar'
    $anchor = ConvertTo-StateRecord -State 'none' -Detail 'no-sidecar'
    if ($null -ne $directory) {
        $integrity = Test-BundleIntegrity -Directory $directory
        if ([System.IO.File]::Exists((Get-EvidencePath -Name SignatureFile -BaseDirectory $directory))) {
            $signature = Invoke-SealHook -Name 'Test-ReportSignature' -ModuleFile 'ReportSigner.psm1' -Directory $directory -PinName 'PinnedThumbprint' -PinValue $PinnedKeyThumbprint -Allowed $script:SignatureState
        }
        if ([System.IO.File]::Exists((Get-EvidencePath -Name LedgerFile -BaseDirectory $directory))) {
            $anchor = Invoke-SealHook -Name 'Test-LedgerAnchor' -ModuleFile 'LedgerAnchor.psm1' -Directory $directory -PinName 'ServiceCertificatePem' -PinValue $LedgerServiceCertificatePem -Allowed $script:AnchorState
        }
    }

    $valid = ($integrity.State -ceq 'valid') -and ($signature.State -cne 'invalid') -and ($anchor.State -cne 'invalid')
    if ($RequireSigned -and $signature.State -cnotin @('valid', 'valid-unpinned')) { $valid = $false }
    if ($RequireAnchored -and $anchor.State -cnotin @('valid', 'valid-unpinned')) { $valid = $false }
    [pscustomobject][ordered]@{
        Valid     = [bool]$valid
        Integrity = ConvertTo-StateRecord -State $integrity.State -Detail $integrity.Detail
        Signature = $signature
        Anchor    = $anchor
        Export    = [string]$integrity.Export
    }
}

function Get-EvidenceBundleNow {
    # The one reading of the clock in this module: the start and the end of the module result (the bundle itself has no clock: its times are the Run's). A test mocks it.
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow
}

function New-BundleModuleResult {
    # The one result of a run, checked by New-StageModuleResult: stage score, module evidence-bundle, no measurement (this module adds no measurement name). A complete result has a scope of one bundle; every other
    # state has a reason and no scope. The completion time is never before the start.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a result in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'unavailable', 'not-applicable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [object[]]$Finding = @(),
        [string]$ArtifactPath
    )

    $completed = Get-EvidenceBundleNow
    if ($completed -lt $Started) { $completed = $Started }
    $argument = @{
        Stage         = $script:ModuleStage
        ModuleId      = $script:ModuleId
        ModuleVersion = $script:ModuleVersion
        ModuleClass   = $script:ModuleClass
        Maturity      = $script:ModuleMaturity
        StartedAt     = $Started
        CompletedAt   = $completed
        CoverageState = $State
        Finding       = $Finding
    }
    if (-not [string]::IsNullOrEmpty($Reason)) { $argument['Reason'] = $Reason }
    if ($State -ceq 'complete') { $argument['Scope'] = @{ unit = $script:ModuleScopeUnit; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } }
    if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $argument['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @argument
}

function Get-BundleModulePlan {
    # What the module needs: an artifacts folder that exists and holds evidence/work, and no option (the descriptor has none). A problem is the reason customer-config.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][string]$Directory, [Parameter(Mandatory)][hashtable]$Options)

    $problem = $null
    if ($Options.Count -gt 0) { $problem = 'The module takes no option.' }
    elseif ([string]::IsNullOrEmpty($Directory) -or -not [System.IO.Directory]::Exists($Directory)) { $problem = 'The context names no artifacts folder that exists.' }
    elseif (-not [System.IO.Directory]::Exists((Get-EvidencePath -Name WorkDirectory -BaseDirectory $Directory))) { $problem = 'The folder evidence/work of the artifacts folder does not exist: the modules that write the hand-off files have not run.' }
    [pscustomobject]@{ Problem = $problem; ArtifactsDir = $Directory }
}

function Get-BundlePreflight {
    # The one prerequisite row of the module: the artifacts folder and its work directory. It names a place, never a path, and a run that only asks for the row makes no call and writes nothing.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $ok = $null -eq $Plan.Problem
    $row = [ordered]@{
        id      = $script:ReasonCustomerConfig
        ok      = $ok
        kind    = $script:ReasonCustomerConfig
        message = $(if ($ok) { 'The artifacts folder and its evidence/work directory exist.' } else { [string]$Plan.Problem })
    }
    if (-not $ok) { $row['remediation'] = 'Run the modules of the evidence pack that write evidence/work first (evidence-export, compliance-mapper and the optional outputs), and give the module a context with ArtifactsDir and no option.' }
    [pscustomobject]$row
}

function Get-BundleRefusal {
    # The result when the writer or the Run reader refuses: unavailable(engine-error) with one info finding that holds the typed error name and its reason word, and never a message, a path or a value.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord, [Parameter(Mandatory)][datetime]$Started)

    $name = if ($ErrorRecord.FullyQualifiedErrorId -cmatch '\A[A-Za-z]{1,64}\z') { $ErrorRecord.FullyQualifiedErrorId } else { 'EvidenceBundleError' }
    $reason = $ErrorRecord.Exception.Data['Reason']
    $word = if ($reason -is [string] -and $reason -cmatch '\A[a-z0-9-]{1,40}\z') { " ($reason)" } else { '' }
    $finding = @(@{ id = $script:FindingRefused; severity = 'info'; category = $script:FindingCategory; title = "The evidence bundle was not written: $name$word." })
    New-BundleModuleResult -Started $Started -State unavailable -Reason $script:ReasonEngineError -Finding $finding
}

function Invoke-EvidenceBundle {
    <#
    .SYNOPSIS
        The whole run of the evidence-bundle module (stage score): the evidence bundle of the drill, written under evidence/bundle of the artifacts folder.

    .DESCRIPTION
        Returns one native stage-module result for the module evidence-bundle in the stage score. It reads the Run with Get-EvidenceRun (the stage records, the export state, the mappings and the artifacts of
        evidence/work, measured-recovery.json and score-v2-result.json) and writes the bundle with New-EvidenceBundle into evidence/bundle. The result is complete with the scope of one bundle and one info
        finding of the category compliance that names the path evidence/bundle/bundle.json and holds the SHA-256 of the bundle; it has no measurement. unavailable(customer-config) is the answer for an
        artifacts folder or a work directory that is not there, for an option (the module takes none) and for a Run with no result (an empty run is never written as a bundle). unavailable(engine-error) is the
        answer for a refusal of the Run reader or of the writer (a canary, a limit, a path, a bundle that already exists), with one info finding that names the typed error and its reason word and never a
        message. Under -WhatIf the writer writes nothing and the answer is not-applicable(whatif). -Preflight returns the one prerequisite row (id, ok, kind, message and, when not met, remediation) and makes
        no call and writes nothing. The clock is read in one place, Get-EvidenceBundleNow, for the times of the result only.

    .PARAMETER Context
        The stage context (New-StageContext): ArtifactsDir, RunId, CellType and Manifest are read.

    .PARAMETER Options
        None: the module takes no option.

    .PARAMETER Preflight
        Returns the prerequisite row and does nothing else.

    .EXAMPLE
        Invoke-EvidenceBundle -Context $context
    #>
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    $contextMap = ConvertTo-MemberMap -InputObject $Context
    $directory = $null
    if ($null -ne $contextMap -and $contextMap.ContainsKey('ArtifactsDir') -and $contextMap['ArtifactsDir'] -is [string] -and $contextMap['ArtifactsDir'].Length -gt 0) {
        $directory = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($contextMap['ArtifactsDir'])
    }
    $plan = Get-BundleModulePlan -Directory $directory -Options $Options
    if ($Preflight) { return (Get-BundlePreflight -Plan $plan) }
    $started = Get-EvidenceBundleNow
    if ($null -ne $plan.Problem) { return (New-BundleModuleResult -Started $started -State unavailable -Reason $script:ReasonCustomerConfig) }

    try { $run = Get-EvidenceRun -ArtifactsDir $directory -Context $Context }
    catch { return (Get-BundleRefusal -ErrorRecord $_ -Started $started) }
    if (@($run['Results']).Count -eq 0) { return (New-BundleModuleResult -Started $started -State unavailable -Reason $script:ReasonCustomerConfig) }

    try { $written = New-EvidenceBundle -Run $run -OutDir (Get-EvidencePath -Name BundleDirectory -BaseDirectory $directory) -WhatIf:$WhatIfPreference }
    catch { return (Get-BundleRefusal -ErrorRecord $_ -Started $started) }
    if ($null -eq $written) { return (New-BundleModuleResult -Started $started -State not-applicable -Reason $script:ReasonWhatIf) }

    $reference = [string](Get-EvidencePath -Name BundleDirectory) + '/' + [string](Get-EvidencePath -Name BundleFile)
    $finding = @(@{
            id          = $script:FindingWritten
            severity    = 'info'
            category    = $script:FindingCategory
            title       = ('The evidence bundle was written: {0} artifacts, SHA-256 {1}.' -f $written.artifactCount, $written.bundleSha256)
            evidenceRef = $reference
        })
    New-BundleModuleResult -Started $started -State complete -Finding $finding -ArtifactPath $reference
}

Export-ModuleMember -Function ConvertTo-EvidenceResult, Get-EvidenceRun, New-EvidenceBundle, Test-EvidenceBundle, Invoke-EvidenceBundle
