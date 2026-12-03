#Requires -Version 7.4

<#
.SYNOPSIS
    The sequential, in-process orchestrator of scan modules and the gate outcome.

.DESCRIPTION
    Invoke-ScanEngines runs the enabled modules of a resolved profile one after the other, in this process, so Pester
    mocks work. A module that throws or returns the wrong thing becomes an unavailable result and the others still run.
    So does a module that throws ScanDeadlineExceeded, but the deadline is cooperative: a module that ignores it is not
    stopped (the limits of a run are in the help of Invoke-ScanEngines). The orchestrator is fail closed: a result that
    breaks the scan-result contract is never kept as it is, and a module with no implementation is unavailable(not-implemented), never complete.

        Invoke-ScanEngines -Entry <object[]> -Context <pscustomobject> [-EngineRoot <string>]

    -Entry is the entries[] of Resolve-ScanProfile. -Context is the scan-module-context contract ScanContext (CellType is required; ArtifactsDir,
    RestoredRefs, DeadlineUtc and the rest are read when present). It returns an object with:
        results      one scan result for each module that ran or was recommended but disabled, ordered by id
        coverage     recommended[], incomplete[] and requiredIncomplete[], ordered by id
        gate         what Get-ScanGateOutcome says about results
        diagnostics  id, reason and a redacted message for each module the orchestrator had to replace. The message is cleaned by
                     ConvertTo-ScanRedactedMessage of ScanEngine.Common; the warnings and the host text a module writes pass through
                     as it wrote them.

    Each result is also written to <ArtifactsDir>/scan-engines/<id>.json, and nothing is written anywhere else. mode and
    required of each result are the profile's, not the module's. Modules of class ai-triage run last and are the only ones
    that receive Context.PriorResults.

    Get-ScanGateOutcome says whether the results fail the stage:
        outcome   failed or passed
        reasons   <code>:<module-id> in id order; gate-finding first, then required-incomplete
    Weight never decides blocking.

    ConvertTo-ScanEngineResultsPayload builds the value of the ScanEngineResults column of BCDRValidationResult_CL from a stage-4
    result v2 and the CELL type: counts and reason tokens only, at most 32 modules (the row contract of the scan results). It is pure and
    refuses a result that is not what the scan-result contract and the stage-4-result contract say with ScanEngineResultsInvalid.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: a test that mocks az in ScanEngine.Common must keep its mock when this module is imported again.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
# Also without -Force: ScanEngine.Common and ScanProfile load the same JSON module, and a second load would replace the one they hold.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')

$script:DefaultEngineRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'scan-engines'))
$script:ResultSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'scan-engine-result.schema.json'))
$script:ScriptNamePattern = '^[A-Za-z0-9][A-Za-z0-9._-]*\.ps1(?![\s\S])'
$script:TokenPattern = '^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])'
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
$script:CheckedSchemas = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$script:BlockingSeverities = [System.Collections.Generic.HashSet[string]]::new([string[]]@('critical', 'high'), [System.StringComparer]::Ordinal)
$script:KnownSeverities = [System.Collections.Generic.HashSet[string]]::new([string[]]@('critical', 'high', 'medium', 'low', 'info'), [System.StringComparer]::Ordinal)
$script:Modes = [System.Collections.Generic.HashSet[string]]::new([string[]]@('gate', 'advisory'), [System.StringComparer]::Ordinal)
$script:States = [System.Collections.Generic.HashSet[string]]::new([string[]]@('complete', 'partial', 'skipped', 'unavailable', 'not-applicable'), [System.StringComparer]::Ordinal)
$script:IncompleteStates = [System.Collections.Generic.HashSet[string]]::new([string[]]@('partial', 'skipped', 'unavailable'), [System.StringComparer]::Ordinal)
# The limits of the ScanEngineResults value are the row contract of the scan results: the reader drops what exceeds them.
$script:VersionPattern = '^[0-9A-Za-z][0-9A-Za-z._+-]{0,63}(?![\s\S])'
$script:MaxPayloadModules = 32
$script:MaxFindingCount = 1000000

function New-ScanOrchestratorError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Get-ScanProperty {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-ScanMemberValue {
    # The value of a member of a dictionary or an object, or $null when there is none, with an array handed back as the one value it is.
    # Get-ScanProperty outputs what it finds, and a function that outputs an array gives its caller the elements: a list of one turns
    # into its element and an empty list into nothing. The payload builder has to tell a list from what is in it.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    $value = $null
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { $value = $InputObject[$Name] }
    }
    elseif ($null -ne $InputObject) {
        $property = $InputObject.PSObject.Properties[$Name]
        if ($null -ne $property) { $value = $property.Value }
    }
    , $value
}

function Get-ScanResultSchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not (Test-Path -LiteralPath $script:ResultSchemaPath -PathType Leaf)) {
        throw (New-ScanOrchestratorError -ErrorId 'ScanOrchestratorInvalid' -Message 'The result schema scan-engine-result.schema.json was not found.')
    }
    $text = [System.IO.File]::ReadAllText($script:ResultSchemaPath, $script:Utf8Strict)
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text)))
    if (-not $script:CheckedSchemas.Contains($hash)) {
        # Test-Json answers true for every input when the schema text cannot be parsed, so prove it refuses an empty object.
        if (Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue) {
            throw (New-ScanOrchestratorError -ErrorId 'ScanOrchestratorInvalid' -Message 'The result schema accepts an empty object, so it cannot be trusted.')
        }
        $null = $script:CheckedSchemas.Add($hash)
    }
    $text
}

function ConvertTo-ScanUtcTime {
    # The instant a result's startedAt or completedAt names, or $null when it is no date: the scan-result schema asks for the shape of a date
    # only, so 2026-02-30T00:00:00Z reaches here, and a parse that throws would cost every module its result.
    [CmdletBinding()]
    [OutputType([System.Nullable[datetimeoffset]])]
    param([Parameter(Mandatory)][AllowNull()][object]$Value)

    # A result read with ConvertFrom-Json carries a date as a datetime; a result built here carries the ISO text.
    if ($Value -is [datetime]) { return [datetimeoffset]::new($Value.ToUniversalTime()) }
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed }
    $null
}

function Get-ScanResultProblem {
    # Returns the first way a module result breaks the scan-result contract or its class, or $null when it is sound.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$Result,
        [Parameter(Mandatory)][string]$ExpectedId,
        [Parameter(Mandatory)][string]$Class
    )

    if ($null -eq $Result -or $Result -is [string] -or $Result -is [ValueType]) { return 'the module did not return a result object' }
    $schemaErrors = @()
    $json = ConvertTo-ScanJson -InputObject $Result -Depth 20 -Compress
    if (-not (Test-Json -Json $json -Schema (Get-ScanResultSchemaText) -ErrorAction SilentlyContinue -ErrorVariable schemaErrors)) {
        $reason = if (@($schemaErrors).Count -gt 0) { [regex]::Replace($schemaErrors[0].Exception.Message, '^The JSON is not valid with the schema: ', '') } else { 'it does not match the schema' }
        return "the result breaks the scan-result schema: $reason"
    }
    $engineId = Get-ScanProperty -InputObject (Get-ScanProperty -InputObject $Result -Name 'engine') -Name 'id'
    if (-not [string]::Equals([string]$engineId, $ExpectedId, [System.StringComparison]::Ordinal)) { return 'the engine id is not the descriptor id' }
    $started = ConvertTo-ScanUtcTime -Value (Get-ScanProperty -InputObject $Result -Name 'startedAt')
    if ($null -eq $started) { return 'startedAt is not a real date' }
    $completed = ConvertTo-ScanUtcTime -Value (Get-ScanProperty -InputObject $Result -Name 'completedAt')
    if ($null -eq $completed) { return 'completedAt is not a real date' }
    if ($started -gt $completed) { return 'startedAt is after completedAt' }
    $coverage = Get-ScanProperty -InputObject $Result -Name 'coverage'
    if ([string]::Equals([string](Get-ScanProperty -InputObject $coverage -Name 'state'), 'complete', [System.StringComparison]::Ordinal)) {
        $scope = Get-ScanProperty -InputObject $coverage -Name 'scope'
        if ((Get-ScanProperty -InputObject $scope -Name 'inspected') -ne (Get-ScanProperty -InputObject $scope -Name 'total')) { return 'a complete result did not inspect everything' }
    }
    $isTriage = [string]::Equals($Class, 'ai-triage', [System.StringComparison]::Ordinal)
    foreach ($finding in @(Get-ScanProperty -InputObject $Result -Name 'findings')) {
        $category = [string](Get-ScanProperty -InputObject $finding -Name 'category')
        $severity = [string](Get-ScanProperty -InputObject $finding -Name 'severity')
        if (-not $isTriage -and [string]::Equals($category, 'advisory', [System.StringComparison]::Ordinal)) { return 'the category advisory is reserved for ai-triage modules' }
        if ($isTriage -and -not [string]::Equals($severity, 'info', [System.StringComparison]::Ordinal)) { return 'an ai-triage module never reports a finding above info' }
    }
    $null
}

function New-ScanOrchestratorResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Row,
        [Parameter(Mandatory)][ValidateSet('skipped', 'unavailable', IgnoreCase = $false)][string]$State,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][datetime]$StartedAt
    )

    New-ScanEngineResult -EngineId $Row.Id -EngineVersion '0.0.0' -Mode $Row.Mode -Required $Row.Required -StartedAt $StartedAt -CompletedAt ([datetime]::UtcNow) -CoverageState $State -Reason $Reason
}

function Get-ScanEngineRow {
    # One normalised row for each entry: what the orchestrator needs and nothing it has to look up again.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Entry,
        [Parameter(Mandatory)][string]$CellType
    )

    $id = Get-ScanProperty -InputObject $Entry -Name 'id'
    $descriptor = Get-ScanProperty -InputObject $Entry -Name 'descriptor'
    if ($id -isnot [string] -or $id -cnotmatch $script:TokenPattern -or $null -eq $descriptor) {
        throw (New-ScanOrchestratorError -ErrorId 'ScanOrchestratorInvalid' -Message 'An entry needs a token id and its descriptor.')
    }
    $mode = Get-ScanProperty -InputObject $Entry -Name 'mode'
    $enabled = Get-ScanProperty -InputObject $Entry -Name 'enabled'
    $required = Get-ScanProperty -InputObject $Entry -Name 'required'
    if ($mode -isnot [string] -or -not $script:Modes.Contains($mode) -or $enabled -isnot [bool] -or $required -isnot [bool]) {
        throw (New-ScanOrchestratorError -ErrorId 'ScanOrchestratorInvalid' -Message "The entry '$id' needs a mode of gate or advisory and boolean enabled and required members.")
    }
    $options = Get-ScanProperty -InputObject $Entry -Name 'options'
    if ($null -eq $options) { $options = @{} }
    $defaults = Get-ScanProperty -InputObject (Get-ScanProperty -InputObject (Get-ScanProperty -InputObject $descriptor -Name 'defaults') -Name 'byCellType') -Name $CellType
    $recommended = (Get-ScanProperty -InputObject $defaults -Name 'enabled') -eq $true
    $appliesTo = @(Get-ScanProperty -InputObject $descriptor -Name 'appliesTo' | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    $readsEnvironment = $false
    foreach ($target in $appliesTo) { if ([string]::Equals($target, 'environment', [System.StringComparison]::Ordinal)) { $readsEnvironment = $true } }
    $weight = ConvertTo-ScanDouble -Value (Get-ScanProperty -InputObject $descriptor -Name 'weight')
    $scriptName = Get-ScanProperty -InputObject (Get-ScanProperty -InputObject $descriptor -Name 'implementation') -Name 'script'
    [pscustomobject]@{
        Id          = $id
        Enabled     = $enabled
        Mode        = $mode
        Required    = $required
        Options     = $options
        Class       = [string](Get-ScanProperty -InputObject $descriptor -Name 'class')
        # A weight that is no finite number (text, a boolean, a date, NaN, an infinity) counts as 1, as a missing one does.
        Weight      = if ($null -ne $weight) { $weight } else { 1.0 }
        Recommended = $recommended
        # A module that reads restored data and nothing else cannot run when the restore returned no references.
        DataOnly    = ($appliesTo.Count -gt 0) -and -not $readsEnvironment
        Script      = if ($scriptName -is [string] -and $scriptName.Length -gt 0) { $scriptName } else { $null }
    }
}

function Write-ScanResultArtifact {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string]$ArtifactsDir,
        [Parameter(Mandatory)][pscustomobject]$Result,
        [Parameter(Mandatory)][string]$Id
    )

    if ([string]::IsNullOrEmpty($ArtifactsDir)) { return }
    $folder = [System.IO.Path]::Combine($ArtifactsDir, 'scan-engines')
    $null = [System.IO.Directory]::CreateDirectory($folder)
    [System.IO.File]::WriteAllText([System.IO.Path]::Combine($folder, "$Id.json"), (ConvertTo-ScanJson -InputObject $Result -Depth 20), [System.Text.UTF8Encoding]::new($false))
}

function ConvertTo-ScanResultObject {
    # A copy the orchestrator may stamp: a dictionary becomes an object, and a datetime timestamp becomes its UTC ISO text.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Result)

    if ($Result -is [System.Collections.IDictionary]) {
        $table = [ordered]@{}
        foreach ($name in $Result.Keys) { $table[[string]$name] = $Result[$name] }
        $copy = [pscustomobject]$table
    }
    else {
        $copy = $Result.PSObject.Copy()
    }
    foreach ($name in @('startedAt', 'completedAt')) {
        $value = Get-ScanProperty -InputObject $copy -Name $name
        if ($value -is [datetime]) {
            $copy.$name = (ConvertTo-ScanUtcTime -Value $value).UtcDateTime.ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', [System.Globalization.CultureInfo]::InvariantCulture)
        }
    }
    $copy
}

function Invoke-ScanEngineEntry {
    # Runs one enabled module. Always returns Result; Diagnostic is set when the orchestrator replaced what the module gave.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Row,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$EngineRoot,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$PriorResult,
        [Parameter(Mandatory)][bool]$NoRefs
    )

    $start = [datetime]::UtcNow
    $replace = {
        param([string]$Reason, [string]$Message)
        [pscustomobject]@{
            Result     = New-ScanOrchestratorResult -Row $Row -State unavailable -Reason $Reason -StartedAt $start
            Diagnostic = [pscustomobject]@{ id = $Row.Id; reason = $Reason; message = (ConvertTo-ScanRedactedMessage -Text $Message) }
        }
    }

    if ($null -eq $Row.Script) { return (& $replace 'not-implemented' 'The descriptor names no implementation script.') }
    if ($Row.Script -cnotmatch $script:ScriptNamePattern) { return (& $replace 'engine-error' 'The descriptor script is not a plain file name.') }
    $path = [System.IO.Path]::Combine($EngineRoot, $Row.Script)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return (& $replace 'not-implemented' 'The module script does not exist under the engine root.') }
    if ($Row.DataOnly -and $NoRefs) { return (& $replace 'no-restored-refs' 'The restore returned no references and this module reads restored data.') }

    $deadline = Get-ScanDeadline -Start $start -Option $Row.Options
    $contextDeadline = Get-ScanProperty -InputObject $Context -Name 'DeadlineUtc'
    if ($null -ne $contextDeadline -and ([datetime]$contextDeadline).ToUniversalTime() -lt $deadline) { $deadline = ([datetime]$contextDeadline).ToUniversalTime() }

    $moduleContext = $Context.PSObject.Copy()
    Add-Member -InputObject $moduleContext -NotePropertyName 'DeadlineUtc' -NotePropertyValue $deadline -Force
    Add-Member -InputObject $moduleContext -NotePropertyName 'PriorResults' -NotePropertyValue ([object[]]@($PriorResult)) -Force
    $options = @{}
    if ($Row.Options -is [System.Collections.IDictionary]) { foreach ($name in $Row.Options.Keys) { $options[[string]$name] = $Row.Options[$name] } }

    try {
        foreach ($check in @(& $path -Context $moduleContext -Options $options -Preflight)) {
            $ok = Get-ScanProperty -InputObject $check -Name 'ok'
            if ($ok -is [bool] -and $ok) { continue }
            $checkId = [string](Get-ScanProperty -InputObject $check -Name 'id')
            if ($ok -isnot [bool] -or $checkId -cnotmatch $script:TokenPattern) { return (& $replace 'engine-error' 'The preflight returned a row with no ok flag or no token id.') }
            return [pscustomobject]@{
                Result     = New-ScanOrchestratorResult -Row $Row -State unavailable -Reason $checkId -StartedAt $start
                Diagnostic = $null
            }
        }
    }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { return (& $replace 'timeout' 'The module deadline passed during the preflight.') }
        return (& $replace 'engine-error' "The preflight threw: $($_.Exception.Message)")
    }

    try {
        $output = @(& $path -Context $moduleContext -Options $options)
    }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { return (& $replace 'timeout' 'The module deadline passed.') }
        return (& $replace 'engine-error' "The module threw: $($_.Exception.Message)")
    }
    if ($output.Count -ne 1) { return (& $replace 'engine-error' "The module returned $($output.Count) objects; it must return one result.") }
    # Whatever the check of the result does, a failure of it is this module's and nobody else's: the text of the exception is dropped,
    # because the module wrote what the exception is about.
    try {
        $problem = Get-ScanResultProblem -Result $output[0] -ExpectedId $Row.Id -Class $Row.Class
        if ($null -ne $problem) { return (& $replace 'engine-error' "The module result was refused: $problem.") }

        # The profile decides mode and required; the module only reports what it found.
        $result = ConvertTo-ScanResultObject -Result $output[0]
        Add-Member -InputObject $result -NotePropertyName 'mode' -NotePropertyValue $Row.Mode -Force
        Add-Member -InputObject $result -NotePropertyName 'required' -NotePropertyValue $Row.Required -Force
    }
    catch {
        return (& $replace 'engine-error' 'The module result could not be checked.')
    }
    [pscustomobject]@{ Result = $result; Diagnostic = $null }
}

function Get-ScanGateOutcome {
    <#
    .SYNOPSIS
        Says whether a set of scan results fails the stage.

    .DESCRIPTION
        The outcome is failed when a module in gate mode has a high or critical finding, or a module in gate mode that is
        required has the coverage state partial, skipped or unavailable (a recommended module that is switched off is a
        skipped result, so it counts). A required module that is not-applicable never blocks, an advisory module never
        blocks in any state, and an empty list passes. The weight of a module is irrelevant: it only decides membership of
        the score. reasons holds one <code>:<module-id> entry for each way a module fails, ordered by module id whatever the
        order of -Result, with gate-finding before required-incomplete for a module that fails both ways.

        A result that is not scan-result shaped, or a finding with no severity or one that is unknown, throws
        ScanGateInputInvalid: nothing is passed by default.

    .PARAMETER Result
        scan-result objects.

    .EXAMPLE
        (Get-ScanGateOutcome -Result $run.results).outcome
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Result)

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Result)) {
        if ($null -eq $item) { continue }
        $id = Get-ScanProperty -InputObject (Get-ScanProperty -InputObject $item -Name 'engine') -Name 'id'
        $mode = Get-ScanProperty -InputObject $item -Name 'mode'
        $required = Get-ScanProperty -InputObject $item -Name 'required'
        $state = Get-ScanProperty -InputObject (Get-ScanProperty -InputObject $item -Name 'coverage') -Name 'state'
        if ($id -isnot [string] -or $id.Length -eq 0 -or $mode -isnot [string] -or -not $script:Modes.Contains($mode) -or $required -isnot [bool] -or $state -isnot [string] -or -not $script:States.Contains($state)) {
            throw (New-ScanOrchestratorError -ErrorId 'ScanGateInputInvalid' -Message 'A result has no engine id, mode, required flag or coverage state that the scan-result contract names.')
        }
        $blocking = $false
        foreach ($finding in @(Get-ScanProperty -InputObject $item -Name 'findings')) {
            if ($null -eq $finding) { continue }
            $severity = Get-ScanProperty -InputObject $finding -Name 'severity'
            if ($severity -isnot [string] -or -not $script:KnownSeverities.Contains($severity)) {
                throw (New-ScanOrchestratorError -ErrorId 'ScanGateInputInvalid' -Message "The result of '$id' has a finding with no severity or one that is unknown.")
            }
            if ($script:BlockingSeverities.Contains($severity)) { $blocking = $true }
        }
        $isGate = [string]::Equals($mode, 'gate', [System.StringComparison]::Ordinal)
        $rows.Add([pscustomobject]@{
                Id         = $id
                Finding    = ($isGate -and $blocking)
                Incomplete = ($isGate -and $required -and $script:IncompleteStates.Contains($state))
            })
    }
    $rows.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.Id, [string]$right.Id) })
    $reasons = [System.Collections.Generic.List[string]]::new()
    foreach ($row in $rows) {
        if ($row.Finding) { $reasons.Add("gate-finding:$($row.Id)") }
        if ($row.Incomplete) { $reasons.Add("required-incomplete:$($row.Id)") }
    }
    [pscustomobject]@{
        outcome = if ($reasons.Count -gt 0) { 'failed' } else { 'passed' }
        reasons = $reasons.ToArray()
    }
}

function Invoke-ScanEngines {
    <#
    .SYNOPSIS
        Runs the enabled scan modules of a resolved profile, one after the other, and returns their results.

    .DESCRIPTION
        See the module help. A module with no script, or whose script file is missing, is unavailable(not-implemented); a
        module that reads restored data when the restore returned none is unavailable(no-restored-refs); a failed
        preflight is unavailable(<prerequisite id>) and the module does not run; a thrown ScanDeadlineExceeded is
        unavailable(timeout); any other exception, a wrong return value or a result that breaks the scan-result contract is
        unavailable(engine-error) with a redacted message in diagnostics. A recommended module the profile switched off
        is a skipped result with the reason disabled. DeadlineUtc of each module is its start plus
        options.timeoutMinutes (15 minutes when it has none), or the context's own deadline when that is earlier.

        Limits of a run (modules run in this process; the concurrent execution of modules is deferred). The core-security group, which builds the
        first modules that call Azure, revisits them. The deadline is cooperative: nothing watches the clock and the time is not
        checked when a module returns. A module that runs past its deadline becomes unavailable(timeout) only when it throws
        ScanDeadlineExceeded, which Invoke-ScanAzRest does when the deadline has passed before it sends a request. A module that
        never returns hangs the stage, and a result that comes back after the deadline is kept as it is. A module runs in this
        process, so a change it makes to process-wide state (the working folder, $env: and $global: values) stays after it
        returns, for the next module and for the caller. Each module gets a shallow copy of the context (PSObject.Copy()):
        DeadlineUtc and PriorResults are its own, but the objects inside the copy, such as the entries of RestoredRefs, are the
        caller's, so a change to one of them is seen by the modules that run after it and by the caller.

    .PARAMETER Entry
        The entries[] of Resolve-ScanProfile.

    .PARAMETER Context
        The ScanContext. CellType is required.

    .PARAMETER EngineRoot
        The folder of module scripts. Defaults to src/scripts/dr-pipeline/scan-engines.

    .EXAMPLE
        $run = Invoke-ScanEngines -Entry $profile.entries -Context $context
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name Invoke-ScanEngines is fixed by the scan-scoring contract and by the plans that call it.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entry,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [ValidateNotNullOrEmpty()][string]$EngineRoot = $script:DefaultEngineRoot
    )

    $cellType = Get-ScanProperty -InputObject $Context -Name 'CellType'
    if ($cellType -isnot [string] -or $cellType.Length -eq 0) {
        throw (New-ScanOrchestratorError -ErrorId 'ScanOrchestratorInvalid' -Message 'The context has no CellType.')
    }
    $root = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($EngineRoot)
    $artifactsDir = Get-ScanProperty -InputObject $Context -Name 'ArtifactsDir'
    if ($artifactsDir -is [string] -and $artifactsDir.Length -gt 0) { $artifactsDir = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($artifactsDir) } else { $artifactsDir = $null }
    $noRefs = @(@(Get-ScanProperty -InputObject $Context -Name 'RestoredRefs') | Where-Object { $null -ne $_ }).Count -eq 0

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Entry)) {
        if ($null -ne $item) { $rows.Add((Get-ScanEngineRow -Entry $item -CellType $cellType)) }
    }
    $rows.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.Id, [string]$right.Id) })
    for ($index = 1; $index -lt $rows.Count; $index++) {
        if ([string]::Equals([string]$rows[$index].Id, [string]$rows[$index - 1].Id, [System.StringComparison]::Ordinal)) {
            throw (New-ScanOrchestratorError -ErrorId 'ScanOrchestratorInvalid' -Message "The entry '$($rows[$index].Id)' appears twice.")
        }
    }

    # Run order: every module but ai-triage in id order, then the ai-triage modules in id order.
    $runOrder = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $rows) { if (-not [string]::Equals($row.Class, 'ai-triage', [System.StringComparison]::Ordinal)) { $runOrder.Add($row) } }
    foreach ($row in $rows) { if ([string]::Equals($row.Class, 'ai-triage', [System.StringComparison]::Ordinal)) { $runOrder.Add($row) } }

    $results = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $diagnostics = [System.Collections.Generic.List[object]]::new()
    $ran = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $runOrder) {
        if (-not $row.Enabled) {
            if ($row.Recommended) {
                $results[$row.Id] = New-ScanOrchestratorResult -Row $row -State skipped -Reason 'disabled' -StartedAt ([datetime]::UtcNow)
                Write-ScanResultArtifact -ArtifactsDir $artifactsDir -Result $results[$row.Id] -Id $row.Id
            }
            continue
        }
        $prior = [object[]]@()
        if ([string]::Equals($row.Class, 'ai-triage', [System.StringComparison]::Ordinal)) { $prior = $ran.ToArray() }
        $outcome = Invoke-ScanEngineEntry -Row $row -Context $Context -EngineRoot $root -PriorResult $prior -NoRefs $noRefs
        $results[$row.Id] = $outcome.Result
        if ($null -ne $outcome.Diagnostic) { $diagnostics.Add($outcome.Diagnostic) }
        $ran.Add($outcome.Result)
        Write-ScanResultArtifact -ArtifactsDir $artifactsDir -Result $outcome.Result -Id $row.Id
    }

    $ordered = [System.Collections.Generic.List[object]]::new()
    $recommended = [System.Collections.Generic.List[string]]::new()
    $incomplete = [System.Collections.Generic.List[string]]::new()
    foreach ($row in $rows) {
        if ($row.Recommended) { $recommended.Add($row.Id) }
        if (-not $results.ContainsKey($row.Id)) { continue }
        $result = $results[$row.Id]
        $ordered.Add($result)
        $state = [string](Get-ScanProperty -InputObject $result.coverage -Name 'state')
        # D of the scan-scoring contract: recommended or enabled, minus not-applicable, minus weight 0.
        if (($row.Recommended -or $row.Enabled) -and $row.Weight -gt 0 -and -not [string]::Equals($state, 'not-applicable', [System.StringComparison]::Ordinal) -and -not [string]::Equals($state, 'complete', [System.StringComparison]::Ordinal)) {
            $incomplete.Add($row.Id)
        }
    }
    $gate = Get-ScanGateOutcome -Result $ordered.ToArray()
    $requiredIncomplete = [string[]]@($gate.reasons | Where-Object { $_.StartsWith('required-incomplete:', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.Substring('required-incomplete:'.Length) })
    $diagnostics.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.id, [string]$right.id) })
    [pscustomobject]@{
        results     = $ordered.ToArray()
        coverage    = [pscustomobject]@{ recommended = $recommended.ToArray(); incomplete = $incomplete.ToArray(); requiredIncomplete = $requiredIncomplete }
        gate        = $gate
        diagnostics = $diagnostics.ToArray()
    }
}

function ConvertTo-ScanEngineResultsPayload {
    <#
    .SYNOPSIS
        Builds the value of the ScanEngineResults column of BCDRValidationResult_CL from a stage-4 result v2.

    .DESCRIPTION
        The value is {schemaVersion, cellType, modules}: schemaVersion is "1.0", cellType is -CellType, and modules holds one entry for
        each engine result of the stage-4 result, at most 32, in ordinal id order whatever the order they came in. A module is
        {id, version, mode, required, coverage {state, reason?, fraction}, findingCounts {critical, high, medium, low, info}}.

        reason is present exactly when state is not complete, and it is the reason code of the module only when that is a lowercase token
        (^[a-z0-9][a-z0-9-]{0,63}$); anything else, or no reason, is written as unspecified, never as text. version is the version of the
        module when it is a simple token of at most 64 characters, else unspecified. fraction is 0 to 1, read as a number in any number type
        (a big integer too; 0 and 1 are whole numbers). The counts come from engines[].findings[].severity and stop at 1,000,000. No finding
        title, resource reference, message, source or path is read into the value: those are the limits of the row contract that the reader
        of the table enforces.

        The function is pure: data in, data out. It reads no file, no clock and no environment, and it changes nothing it is given. A
        stage-4 result that is not what the scan-result contract and the stage-4-result contract say (a schemaVersion other than 2.0, no engines list, an engine with no id that is
        a token, a mode, a required flag, a coverage state or a fraction that is not allowed, a finding with no known severity, two
        engines with one id, or a profile resolved for another CELL type than -CellType) throws ScanEngineResultsInvalid, and nothing is
        built from it. The message names the position in engines and never what the module said.

    .PARAMETER Stage4Result
        The stage-4 result v2 (stage-4-result.json, read back or as the stage built it).

    .PARAMETER CellType
        The CELL type the drill ran with: validation-twin, recovery-twin-ephemeral, recovery-twin-persistent, forensic or analytics.

    .EXAMPLE
        $result = Get-Content .\stage-4-result.json -Raw | ConvertFrom-Json -Depth 30
        $row['ScanEngineResults'] = ConvertTo-ScanEngineResultsPayload -Stage4Result $result -CellType forensic
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Stage4Result,
        [Parameter(Mandatory)][ValidateSet('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics', IgnoreCase = $false)][string]$CellType
    )

    $schemaVersion = Get-ScanMemberValue -InputObject $Stage4Result -Name 'schemaVersion'
    if ($schemaVersion -isnot [string] -or -not [string]::Equals($schemaVersion, '2.0', [System.StringComparison]::Ordinal)) {
        throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message 'The stage 4 result is not a version 2.0 result.')
    }
    $profileCellType = Get-ScanMemberValue -InputObject (Get-ScanMemberValue -InputObject $Stage4Result -Name 'profile') -Name 'cellType'
    if ($profileCellType -is [string] -and -not [string]::Equals($profileCellType, $CellType, [System.StringComparison]::Ordinal)) {
        throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message 'The stage 4 result was resolved for another CELL type than the one asked for.')
    }
    $engines = Get-ScanMemberValue -InputObject $Stage4Result -Name 'engines'
    if ($engines -isnot [System.Collections.IList]) {
        throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message 'The stage 4 result has no engines list.')
    }

    $modules = [System.Collections.Generic.List[object]]::new()
    for ($position = 0; $position -lt $engines.Count; $position++) {
        $item = $engines[$position]
        $engine = Get-ScanMemberValue -InputObject $item -Name 'engine'
        $id = Get-ScanMemberValue -InputObject $engine -Name 'id'
        if ($id -isnot [string] -or $id -cnotmatch $script:TokenPattern) {
            throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message "engines[$position] has no id that is a token.")
        }
        $mode = Get-ScanMemberValue -InputObject $item -Name 'mode'
        if ($mode -isnot [string] -or -not $script:Modes.Contains($mode)) {
            throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message "engines[$position] has a mode that is neither gate nor advisory.")
        }
        $required = Get-ScanMemberValue -InputObject $item -Name 'required'
        if ($required -isnot [bool]) {
            throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message "engines[$position] has no required flag.")
        }
        $coverage = Get-ScanMemberValue -InputObject $item -Name 'coverage'
        $state = Get-ScanMemberValue -InputObject $coverage -Name 'state'
        if ($state -isnot [string] -or -not $script:States.Contains($state)) {
            throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message "engines[$position] has no coverage state that the scan-result contract names.")
        }
        $fraction = Get-ScanMemberValue -InputObject $coverage -Name 'fraction'
        $number = ConvertTo-ScanDouble -Value $fraction
        if ($null -eq $number -or $number -lt 0.0 -or $number -gt 1.0) {
            throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message "engines[$position] has a coverage fraction that is not a number from 0 to 1.")
        }
        $fractionOut = if ($number -eq 0.0) { 0 } elseif ($number -eq 1.0) { 1 } else { $number }

        $coverageOut = [ordered]@{ state = $state }
        if (-not [string]::Equals($state, 'complete', [System.StringComparison]::Ordinal)) {
            $reason = Get-ScanMemberValue -InputObject $coverage -Name 'reason'
            $coverageOut['reason'] = if ($reason -is [string] -and $reason -cmatch $script:TokenPattern) { $reason } else { 'unspecified' }
        }
        $coverageOut['fraction'] = $fractionOut

        $version = Get-ScanMemberValue -InputObject $engine -Name 'version'
        $versionOut = if ($version -is [string] -and $version -cmatch $script:VersionPattern) { $version } else { 'unspecified' }

        $counts = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
        foreach ($name in @('critical', 'high', 'medium', 'low', 'info')) { $counts[$name] = 0 }
        $findings = Get-ScanMemberValue -InputObject $item -Name 'findings'
        foreach ($finding in $findings) {
            if ($null -eq $finding) { continue }
            $severity = Get-ScanMemberValue -InputObject $finding -Name 'severity'
            if ($severity -isnot [string] -or -not $script:KnownSeverities.Contains($severity)) {
                throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message "engines[$position] has a finding with no severity or one that is unknown.")
            }
            if ($counts[$severity] -lt $script:MaxFindingCount) { $counts[$severity]++ }
        }

        $modules.Add([pscustomobject][ordered]@{
                id            = $id
                version       = $versionOut
                mode          = $mode
                required      = $required
                coverage      = [pscustomobject]$coverageOut
                findingCounts = [pscustomobject][ordered]@{ critical = $counts['critical']; high = $counts['high']; medium = $counts['medium']; low = $counts['low']; info = $counts['info'] }
            })
    }

    $modules.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.id, [string]$right.id) })
    for ($index = 1; $index -lt $modules.Count; $index++) {
        if ([string]::Equals([string]$modules[$index].id, [string]$modules[$index - 1].id, [System.StringComparison]::Ordinal)) {
            throw (New-ScanOrchestratorError -ErrorId 'ScanEngineResultsInvalid' -Message 'Two engine results of the stage 4 result have the same id.')
        }
    }
    $kept = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt [Math]::Min($modules.Count, $script:MaxPayloadModules); $index++) { $kept.Add($modules[$index]) }
    [pscustomobject][ordered]@{ schemaVersion = '1.0'; cellType = $CellType; modules = $kept.ToArray() }
}

Export-ModuleMember -Function Invoke-ScanEngines, Get-ScanGateOutcome, ConvertTo-ScanEngineResultsPayload
