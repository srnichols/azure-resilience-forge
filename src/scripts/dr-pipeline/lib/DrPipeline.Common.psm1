#Requires -Version 7.4

<#
.SYNOPSIS
    Shared helper module for the DR validation drill pipeline.

.DESCRIPTION
    Provides common utilities for the 6-stage DR drill pipeline:
    - Safety guards: Assert-NotSourceCellRg, Assert-WhatIfWithinTwin
    - Result creation: New-StageResult (with an evidence label)
    - Result output: Write-StageResult
    - Run ID generation: New-DrillRunId
    - Evidence: Test-MockPluginPath, Get-StageEvidence, Get-EvidenceAssessment, ConvertTo-StageArtifact
    - What a plug-in reports: Get-PluginDataField, Get-PluginDataCount, Assert-PluginDidWork
    - What the drill reports: Get-DrillVerdict
    - What a deployment reports: Get-DeploymentOutputValue

    Evidence is the rule that keeps a score built on fixtures from being quoted as a recovery result: every stage
    that calls a plug-in labels its result mock, plugin or live, and the label travels into the artifact, the score
    and the line the driver prints last.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The dispatcher that returns fixtures (tests/drill-pipeline/mock-plugin). Anything with this name, or in this folder,
# is the mock, wherever it was copied to.
$script:MockDispatcherName = 'Invoke-MockPlugin.ps1'
$script:MockPluginDirectory = [System.IO.Path]::GetFullPath(
    (Join-Path $PSScriptRoot '..' '..' '..' '..' 'tests' 'drill-pipeline' 'mock-plugin'))

function Assert-NotSourceCellRg {
    <#
    .SYNOPSIS
        Guards against accidentally targeting the source CELL resource group.

    .DESCRIPTION
        Compares TwinRg and SourceCellRg (case-insensitive, trimmed).
        Throws a terminating error if they match.

    .PARAMETER TwinRg
        The target twin resource group name.

    .PARAMETER SourceCellRg
        The source cell resource group name that must NOT be targeted.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$TwinRg,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SourceCellRg
    )

    $normalizedTwin   = $TwinRg.Trim()
    $normalizedSource = $SourceCellRg.Trim()

    if ([string]::Equals($normalizedTwin, $normalizedSource, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "SAFETY GUARD: TwinRg '$TwinRg' must not equal SourceCellRg '$SourceCellRg'. " +
              "DR drill operations must never target the source CELL."
    }

    Write-Verbose "Safety guard passed: TwinRg='$TwinRg' differs from SourceCellRg='$SourceCellRg'"
}

function New-StageResult {
    <#
    .SYNOPSIS
        Creates a standardised stage result object.

    .PARAMETER StageName
        Name of the pipeline stage (e.g., 'deploy', 'restore').

    .PARAMETER StageNumber
        Stage ordinal (1-6).

    .PARAMETER Status
        Result status: Pass, Fail, or Skip.

    .PARAMETER DurationMs
        Stage execution duration in milliseconds.

    .PARAMETER RunId
        The drill run identifier.

    .PARAMETER Details
        Optional details string.

    .PARAMETER ErrorMessage
        Optional error message when Status is Fail.

    .PARAMETER Evidence
        Where the data behind the result came from: mock (fixtures or simulated data), plugin (a plug-in that did not
        say its data is live), live (a plug-in that says it observed the recovered twin) or mixed (stage 6, over inputs
        that differ). Empty when the stage does not say. Anything that is not live is not a recovery result.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$StageName,

        [Parameter(Mandatory)]
        [ValidateRange(1, 6)]
        [int]$StageNumber,

        [Parameter(Mandatory)]
        [ValidateSet('Pass', 'Fail', 'Skip')]
        [string]$Status,

        [Parameter()]
        [double]$DurationMs = 0,

        [Parameter()]
        [string]$RunId = '',

        [Parameter()]
        [string]$Details = '',

        [Parameter()]
        [string]$ErrorMessage = '',

        [Parameter()]
        [ValidateSet('', 'mock', 'plugin', 'live', 'mixed')]
        [string]$Evidence = ''
    )

    [PSCustomObject]@{
        StageName    = $StageName
        StageNumber  = $StageNumber
        Status       = $Status
        DurationMs   = $DurationMs
        RunId        = $RunId
        Details      = $Details
        ErrorMessage = $ErrorMessage
        Timestamp    = [DateTimeOffset]::UtcNow.ToString('o')
        Evidence     = $Evidence
    }
}

function Get-ResultText {
    # The text of a property of a stage result, a plug-in finding or any other object, or '' when it has no such property.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowNull()] $Result,
        [Parameter(Mandatory)] [string]$Name
    )

    if ($null -eq $Result) { return '' }
    $property = $Result.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return '' }
    [string]$property.Value
}

function Write-StageResult {
    <#
    .SYNOPSIS
        Outputs a stage result in a consistent format: status, duration, evidence label, details and error.

    .PARAMETER Result
        A stage result object from New-StageResult.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [PSCustomObject]$Result
    )

    process {
        $icon = switch ($Result.Status) {
            'Pass' { '[PASS]' }
            'Fail' { '[FAIL]' }
            'Skip' { '[SKIP]' }
        }
        $line = "$icon Stage $($Result.StageNumber) ($($Result.StageName)): $($Result.Status) — $([math]::Round($Result.DurationMs, 0))ms"

        $evidence = Get-ResultText -Result $Result -Name 'Evidence'
        if ($evidence) {
            $line += " — evidence: $evidence"
        }
        $details = Get-ResultText -Result $Result -Name 'Details'
        if ($details) {
            $line += " — $details"
        }
        $errorMessage = Get-ResultText -Result $Result -Name 'ErrorMessage'
        if ($errorMessage) {
            $line += " — Error: $errorMessage"
        }
        Write-Output $line
    }
}

function New-DrillRunId {
    <#
    .SYNOPSIS
        Generates or validates a drill run ID.

    .PARAMETER RunId
        Optional existing run ID to validate. If empty, generates a new one.

    .DESCRIPTION
        Run IDs follow the pattern: dr-{yyyyMMdd}-{short-guid}.
        Max 40 characters. ASCII letters, digits and hyphens only; the whole string is matched, case-sensitively.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$RunId = ''
    )

    if ([string]::IsNullOrWhiteSpace($RunId)) {
        $date  = (Get-Date -Format 'yyyyMMdd')
        $short = ([guid]::NewGuid().ToString('N').Substring(0, 8))
        return "dr-$date-$short"
    }

    # Validate existing run ID
    if ($RunId.Length -gt 40) {
        throw "RunId '$RunId' exceeds 40-character limit."
    }
    # -cnotmatch and \z, not -notmatch and $: -notmatch ignores case, and under a case-insensitive match the Kelvin sign
    # (U+212A) and the dotted capital I (U+0130) pass for letters; $ also matches before a final line feed.
    if ($RunId -cnotmatch '^[A-Za-z0-9-]+\z') {
        $shown = $RunId -creplace '[^\x20-\x7E]', '?'
        throw "RunId '$shown' contains invalid characters. Only ASCII letters, digits and hyphens are allowed (a character that is not printable ASCII is shown as ?)."
    }

    return $RunId
}

# ── Evidence: where the data behind a result came from ───────────────────

function Test-MockPluginPath {
    <#
    .SYNOPSIS
        Says whether a plug-in dispatcher path is the repository's mock dispatcher.

    .DESCRIPTION
        True for a file named Invoke-MockPlugin.ps1 wherever it sits, for any script in the mock plug-in folder, and for
        a link, under any name, that points at one of those. A copy of the mock under another name is not recognised
        here; it is labelled plugin, which is still never live.

    .PARAMETER PluginPath
        Path of the dispatcher a stage was given. The file does not have to exist.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$PluginPath
    )

    if ([string]::IsNullOrWhiteSpace($PluginPath)) { return $false }

    $candidates = [System.Collections.Generic.List[string]]::new()
    $candidates.Add($PluginPath)
    $item = Get-Item -LiteralPath $PluginPath -ErrorAction SilentlyContinue
    if ($null -ne $item -and $item.LinkTarget) {
        $target = $item.ResolveLinkTarget($true)
        if ($null -ne $target) { $candidates.Add($target.FullName) }
    }

    foreach ($candidate in $candidates) {
        if ([string]::Equals((Split-Path -Path $candidate -Leaf), $script:MockDispatcherName, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
        $fullPath = [System.IO.Path]::GetFullPath($candidate)
        $inMockFolder = $fullPath.StartsWith($script:MockPluginDirectory + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)
        if ($inMockFolder) { return $true }
    }
    return $false
}

function Get-StageEvidence {
    <#
    .SYNOPSIS
        The evidence label of a stage that called a plug-in: mock, plugin or live.

    .DESCRIPTION
        mock for the mock dispatcher, whatever its result says. For any other dispatcher: live only when its own
        result says evidence is live, mock when its result says its data is mock, plugin otherwise. This is the one
        place the rule lives; stages 2 to 5 call it.

    .PARAMETER PluginPath
        Path of the dispatcher the stage called.

    .PARAMETER PluginResult
        What the dispatcher returned. May be null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$PluginPath,

        [Parameter(Mandatory)]
        [AllowNull()]
        $PluginResult
    )

    if (Test-MockPluginPath -PluginPath $PluginPath) { return 'mock' }

    $claim = ''
    if ($null -ne $PluginResult) {
        $claim = Get-ResultText -Result $PluginResult -Name 'evidence'
    }

    switch ($claim.Trim()) {
        'live' { 'live' }
        'mock' { 'mock' }
        default { 'plugin' }
    }
}

function Get-EvidenceAssessment {
    <#
    .SYNOPSIS
        Sums up the evidence labels behind a score: one label, or mixed; whether it can be quoted; the grade to show.

    .DESCRIPTION
        A score is quotable only when every label is live. Otherwise its grade is Simulated when the mock is among
        the labels and Unverified when it is not (a plug-in that did not say live, a stage that gave no label, or no
        label at all). A blank label counts as unlabelled, which is never live.

    .PARAMETER Evidence
        The label of every stage that fed the score.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]]$Evidence
    )

    $labels = @($Evidence | ForEach-Object {
            if ([string]::IsNullOrWhiteSpace($_)) { 'unlabelled' } else { $_.Trim().ToLowerInvariant() }
        })
    $distinct = @($labels | Select-Object -Unique)

    $summary = switch ($distinct.Count) {
        0 { '' }
        1 { $distinct[0] }
        default { 'mixed' }
    }
    $quotable = ($labels.Count -gt 0) -and (@($labels | Where-Object { $_ -ne 'live' }).Count -eq 0)
    $grade = if ($quotable) { '' } elseif ($labels -contains 'mock') { 'Simulated' } else { 'Unverified' }

    [PSCustomObject]@{
        Summary  = $summary
        Quotable = $quotable
        Grade    = $grade
    }
}

function ConvertTo-StageArtifact {
    <#
    .SYNOPSIS
        A copy of a plug-in result, stamped with the run it belongs to and the evidence behind it.

    .DESCRIPTION
        The stage writes this, not the plug-in's own object: stage 6 only reads an artifact whose runId is the run it is
        scoring, so a file left by another run (or by a test) cannot stand in for a stage that failed. A runId or
        evidence the plug-in put on its own result is replaced.

    .PARAMETER PluginResult
        What the plug-in returned.

    .PARAMETER RunId
        The drill run this stage belongs to.

    .PARAMETER Evidence
        The label from Get-StageEvidence.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $PluginResult,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$RunId,

        [Parameter(Mandatory)]
        [ValidateSet('mock', 'plugin', 'live')]
        [string]$Evidence
    )

    $artifact = [ordered]@{
        runId    = $RunId
        evidence = $Evidence
    }
    foreach ($property in $PluginResult.PSObject.Properties) {
        if ($property.Name -in @('runId', 'evidence')) { continue }
        $artifact[$property.Name] = $property.Value
    }
    [PSCustomObject]$artifact
}

function Remove-StageArtifact {
    <#
    .SYNOPSIS
        Removes the result file an earlier attempt of a stage left, before the stage does any work.

    .DESCRIPTION
        Stage 6 trusts a stage's result file by the run id stamped on it. A run id that is used again (a retry, a rerun
        after a fix) would otherwise leave the first attempt's file where a stage that failed this time writes
        nothing, and Stage 6 would score the first attempt as if it were this one. A stage that is really going to run
        therefore removes its own earlier result first, so a stage that fails leaves no file for the run.

        A file that cannot be removed stops the stage: nothing may stand in for a result the stage has not written.
        A path that is not a file (nothing there, or a folder) is left alone.

    .PARAMETER Path
        The result file of the stage, stage-N-result.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }

    if ($PSCmdlet.ShouldProcess($Path, 'Remove the result of an earlier attempt')) {
        try {
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        }
        catch {
            throw "Could not remove the result of an earlier attempt ('$Path'): $($_.Exception.Message). The stage stops: nothing may stand in for a result it has not written."
        }
        Write-Verbose "Removed the result of an earlier attempt: '$Path'"
    }
}

# ── What a plug-in reports ───────────────────────────────────────────────

function Get-PluginDataField {
    <#
    .SYNOPSIS
        A field of the data object of a plug-in result, or a clear message that it is not there.

    .DESCRIPTION
        The contract makes itemsProcessed, itemsFailed, checksRun, checksPassed and findings optional. Under strict
        mode, reading one that is absent is a property-not-found error, so a valid reply failed for the wrong reason.
        This says which field is missing instead.

    .PARAMETER PluginResult
        What the plug-in returned.

    .PARAMETER Name
        The field under data.

    .PARAMETER Optional
        Give null, rather than throw, when the field is absent.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        $PluginResult,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Name,

        [Parameter()]
        [switch]$Optional
    )

    $data = $null
    if ($null -ne $PluginResult) {
        $dataProperty = $PluginResult.PSObject.Properties['data']
        if ($null -ne $dataProperty) { $data = $dataProperty.Value }
    }
    $field = $null
    if ($null -ne $data) { $field = $data.PSObject.Properties[$Name] }

    if ($null -eq $field -or $null -eq $field.Value) {
        if ($Optional) { return $null }
        throw "Plug-in result: field missing: data.$Name. The contract makes it optional, but this stage cannot pass without it."
    }

    # The comma keeps an empty list a list instead of letting it unroll into nothing.
    return , $field.Value
}

function Get-PluginDataCount {
    <#
    .SYNOPSIS
        A count from the data object of a plug-in result, checked to be a non-negative whole number.

    .PARAMETER PluginResult
        What the plug-in returned.

    .PARAMETER Name
        The field under data.

    .PARAMETER Optional
        Give null, rather than throw, when the field is absent.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        $PluginResult,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Name,

        [Parameter()]
        [switch]$Optional
    )

    $value = Get-PluginDataField -PluginResult $PluginResult -Name $Name -Optional:$Optional
    if ($null -eq $value) { return $null }

    $number = 0
    if (-not [int]::TryParse([string]$value, [ref]$number) -or $number -lt 0) {
        throw "Plug-in result: data.$Name must be a non-negative whole number, got '$value'."
    }
    $number
}

function Assert-PluginDidWork {
    <#
    .SYNOPSIS
        Fails a result that processed nothing and checked nothing: that is not evidence of anything.

    .PARAMETER ItemsProcessed
        data.itemsProcessed, or 0 when the plug-in did not report it.

    .PARAMETER ChecksRun
        data.checksRun, or 0 when the plug-in did not report it.

    .PARAMETER StageLabel
        The stage, for the message.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [int]$ItemsProcessed = 0,

        [Parameter()]
        [int]$ChecksRun = 0,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$StageLabel
    )

    if ($ItemsProcessed -le 0 -and $ChecksRun -le 0) {
        throw "$StageLabel reported no work (itemsProcessed=$ItemsProcessed, checksRun=$ChecksRun): a result that processed or checked nothing is not evidence."
    }
}

function Assert-ChecksPassed {
    <#
    .SYNOPSIS
        Fails unless every check a plug-in ran passed.

    .PARAMETER ChecksRun
        data.checksRun.

    .PARAMETER ChecksPassed
        data.checksPassed.

    .PARAMETER StageLabel
        The stage, for the message ('Integrity check', 'Security scan', 'Functional tests').
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int]$ChecksRun,

        [Parameter(Mandatory)]
        [int]$ChecksPassed,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$StageLabel
    )

    if ($ChecksPassed -gt $ChecksRun) {
        throw "${StageLabel}: the plug-in reports $ChecksPassed checks passed but only $ChecksRun run"
    }
    if ($ChecksPassed -ne $ChecksRun) {
        throw "${StageLabel}: $($ChecksRun - $ChecksPassed) of $ChecksRun checks failed"
    }
}

# ── What a deployment reports ────────────────────────────────────────────

function ConvertFrom-JsonText {
    # Parses the JSON an az command printed. Text in front of it or behind it (a warning line) is tolerated.
    # Gives null when there is no JSON to read, so a caller can fail closed.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Text
    )

    $trimmed = $Text.Trim()
    if ($trimmed.Length -eq 0) { return $null }

    $candidates = [System.Collections.Generic.List[string]]::new()
    $candidates.Add($trimmed)
    $first = $trimmed.IndexOf('{')
    $last = $trimmed.LastIndexOf('}')
    if ($first -ge 0 -and $last -gt $first) {
        $candidates.Add($trimmed.Substring($first, $last - $first + 1))
    }

    foreach ($candidate in $candidates) {
        try {
            return ($candidate | ConvertFrom-Json -ErrorAction Stop)
        }
        catch {
            Write-Verbose "Not JSON: $($_.Exception.Message)"
        }
    }
    return $null
}

function Test-ResourceIdUnderScope {
    # True when a resource id is the scope itself or lies beneath it. 'rg-twin-2' is not under 'rg-twin'.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$ResourceId,
        [Parameter(Mandatory)] [string]$Scope
    )

    [string]::Equals($ResourceId, $Scope, [System.StringComparison]::OrdinalIgnoreCase) -or
    $ResourceId.StartsWith($Scope + '/', [System.StringComparison]::OrdinalIgnoreCase)
}

function Assert-WhatIfWithinTwin {
    <#
    .SYNOPSIS
        Fails closed unless a what-if result touches only the twin resource group.

    .DESCRIPTION
        Stage 1 compared typed names: -TwinRg against -SourceCellRg. The group the template really deploys into comes from
        main.bicepparam, so an edit there could point the deployment at the source CELL with every typed guard green.
        The what-if names every resource it would change. Every id must lie in the twin resource group of this
        subscription; one in the source CELL group, in any other group or at subscription scope, a change with no id,
        an unreadable result and a result with no changes at all each stop the stage before it creates anything.

    .PARAMETER WhatIfJson
        What az deployment sub what-if printed.

    .PARAMETER SubscriptionId
        The subscription of the drill.

    .PARAMETER TwinRg
        The twin resource group the drill expects to create.

    .PARAMETER SourceCellRg
        The source CELL resource group, which must never be touched.

    .OUTPUTS
        The number of changes that were checked.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$WhatIfJson,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SubscriptionId,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$TwinRg,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SourceCellRg
    )

    $document = ConvertFrom-JsonText -Text $WhatIfJson
    if ($null -eq $document) {
        throw 'SAFETY GUARD: could not parse the what-if result as JSON, so where the deployment would write cannot be verified (fail-closed).'
    }

    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($arrayName in 'changes', 'potentialChanges') {
        $array = $document.PSObject.Properties[$arrayName]
        if ($null -eq $array -or $null -eq $array.Value) { continue }
        foreach ($change in @($array.Value)) {
            $id = ''
            if ($null -ne $change) {
                $idProperty = $change.PSObject.Properties['resourceId']
                if ($null -ne $idProperty -and $null -ne $idProperty.Value) { $id = [string]$idProperty.Value }
            }
            $entries.Add([PSCustomObject]@{ Array = $arrayName; Id = $id })
        }
    }

    if ($entries.Count -eq 0) {
        throw 'SAFETY GUARD: the what-if result lists no changes, so nothing proves where the deployment would write (fail-closed).'
    }

    $withoutId = @($entries | Where-Object { [string]::IsNullOrWhiteSpace($_.Id) })
    if ($withoutId.Count -gt 0) {
        throw "SAFETY GUARD: the what-if result has $($withoutId.Count) change(s) with no resource id (in $($withoutId[0].Array)), so their target cannot be verified (fail-closed)."
    }

    $twinScope = "/subscriptions/$SubscriptionId/resourceGroups/$TwinRg"
    $sourceScope = "/subscriptions/$SubscriptionId/resourceGroups/$SourceCellRg"

    $list = {
        param($Items)
        $shown = @($Items | Select-Object -First 5 | ForEach-Object { "$($_.Id) ($($_.Array))" })
        $more = if (@($Items).Count -gt 5) { " (+$(@($Items).Count - 5) more)" } else { '' }
        ($shown -join '; ') + $more
    }

    $inSource = @($entries | Where-Object { Test-ResourceIdUnderScope -ResourceId $_.Id -Scope $sourceScope })
    if ($inSource.Count -gt 0) {
        throw "SAFETY GUARD: the what-if result would change $($inSource.Count) resource(s) in the source CELL resource group '$SourceCellRg': $(& $list $inSource). Nothing was deployed."
    }

    $outside = @($entries | Where-Object { -not (Test-ResourceIdUnderScope -ResourceId $_.Id -Scope $twinScope) })
    if ($outside.Count -gt 0) {
        throw "SAFETY GUARD: the what-if result puts $($outside.Count) change(s) outside the twin resource group '$TwinRg' (subscription $SubscriptionId): $(& $list $outside). Nothing was deployed."
    }

    $entries.Count
}

function Get-NativeStdoutText {
    <#
    .SYNOPSIS
        The text a native command printed to stdout, without the stderr lines that 2>&1 mixes in.

    .DESCRIPTION
        `$output = & az ... 2>&1` holds the stdout lines as strings and each stderr line as an error record. Text that
        is to be parsed as JSON must not contain a warning az printed to stderr, so only the stdout lines are kept.

    .PARAMETER Output
        What the command returned.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Output
    )

    $lines = @($Output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $lines -join "`n"
}

function Get-DeploymentOutputValue {
    <#
    .SYNOPSIS
        The value of one output of a deployment, from what az deployment sub create printed, or null.

    .PARAMETER DeploymentJson
        What az printed for the deployment.

    .PARAMETER Name
        The output name (matched without regard to case).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$DeploymentJson,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Name
    )

    $document = ConvertFrom-JsonText -Text $DeploymentJson
    if ($null -eq $document) { return $null }

    $node = $document
    foreach ($step in 'properties', 'outputs', $Name, 'value') {
        if ($null -eq $node) { return $null }
        $property = $node.PSObject.Properties[$step]
        if ($null -eq $property) { return $null }
        $node = $property.Value
    }
    $node
}

# ── What the drill reports ───────────────────────────────────────────────

function Get-DrillVerdict {
    <#
    .SYNOPSIS
        The outcome of a drill, the line to print last, and the exit code.

    .DESCRIPTION
        A WhatIf run is NOT RUN. A run with a failed stage is FAILED. A real run is INCOMPLETE when a stage was skipped,
        or when its results are not exactly one for each of stages 1 to 6 (the banner says which are missing or
        repeated). Only a run of six passing stages can complete, and then it is PASSED only when every stage that
        feeds the score is live: on the mock plug-in it is SIMULATED, and with a plug-in that did not say its evidence
        is live it is UNVERIFIED. Neither of the last two is a recovery result, and neither is ever printed as PASSED.

        An element of the results that is not a stage result (a null, a string, anything without a status of Pass, Fail
        or Skip and a stage number from 1 to 6) is a failed result: a result nobody can read is never a pass.

    .PARAMETER Result
        The stage results of the run.

    .PARAMETER WasWhatIf
        The run was a WhatIf run: every stage was skipped on purpose.

    .OUTPUTS
        Outcome (NotRun, Failed, Incomplete, Simulated, Unverified, Passed), Banner, ExitCode, Evidence, and the counts
        of passed, failed and skipped stages.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Result,

        [Parameter()]
        [switch]$WasWhatIf
    )

    $all = @($Result)

    # Each element is read without a property error. One that cannot be placed (no status of Pass, Fail or Skip, or no
    # stage number from 1 to 6) is a failure.
    $rows = @($all | ForEach-Object {
            $number = 0
            $placed = [int]::TryParse((Get-ResultText -Result $_ -Name 'StageNumber'), [ref]$number) -and $number -ge 1 -and $number -le 6
            $state = if (-not $placed) {
                'Fail'
            }
            else {
                switch (Get-ResultText -Result $_ -Name 'Status') {
                    'Pass' { 'Pass' }
                    'Skip' { 'Skip' }
                    default { 'Fail' }
                }
            }
            [PSCustomObject]@{
                State    = $state
                Number   = if ($placed) { $number } else { 0 }
                Evidence = Get-ResultText -Result $_ -Name 'Evidence'
            }
        })
    $passed = @($rows | Where-Object { $_.State -eq 'Pass' }).Count
    $skipped = @($rows | Where-Object { $_.State -eq 'Skip' }).Count
    $failed = @($rows | Where-Object { $_.State -eq 'Fail' }).Count

    # One result for each of stages 1 to 6, no more and no fewer.
    $perStage = @{}
    foreach ($row in $rows) {
        if ($row.Number -gt 0) { $perStage[$row.Number] = 1 + [int]$perStage[$row.Number] }
    }
    $missing = @(1..6 | Where-Object { -not $perStage.ContainsKey($_) })
    $repeated = @(1..6 | Where-Object { $perStage.ContainsKey($_) -and $perStage[$_] -gt 1 })
    $evidence = ''

    if ($WasWhatIf) {
        $outcome = 'NotRun'
        $banner = 'DR Drill NOT RUN (WhatIf)'
        $exitCode = 0
    }
    elseif ($failed -gt 0) {
        $outcome = 'Failed'
        $banner = "DR Drill FAILED — $failed stage(s) reported failures."
        if ($skipped -gt 0) { $banner += " $skipped stage(s) were skipped." }
        $exitCode = 1
    }
    elseif ($skipped -gt 0 -or $missing.Count -gt 0 -or $repeated.Count -gt 0) {
        $outcome = 'Incomplete'
        $exitCode = 1
        if ($all.Count -eq 0) {
            $banner = 'DR Drill INCOMPLETE - no stage ran'
        }
        else {
            $problems = [System.Collections.Generic.List[string]]::new()
            if ($skipped -gt 0) { $problems.Add("$skipped stage(s) skipped") }
            if ($missing.Count -gt 0) { $problems.Add("no result for stage(s) $($missing -join ', ')") }
            if ($repeated.Count -gt 0) { $problems.Add("more than one result for stage(s) $($repeated -join ', ')") }
            $banner = "DR Drill INCOMPLETE - $($problems -join '; ')"
        }
    }
    else {
        $labels = @($rows | Where-Object { $_.Number -ge 2 } | ForEach-Object { $_.Evidence })
        $assessment = Get-EvidenceAssessment -Evidence $labels
        $evidence = $assessment.Summary
        $exitCode = 0
        if ($assessment.Quotable) {
            $outcome = 'Passed'
            $banner = 'DR Drill PASSED — all stages completed successfully.'
        }
        elseif ($assessment.Grade -eq 'Simulated') {
            $outcome = 'Simulated'
            $banner = 'DR Drill COMPLETED - SIMULATED (mock plug-in): this score is not a recovery result'
        }
        else {
            $outcome = 'Unverified'
            $banner = 'DR Drill COMPLETED - UNVERIFIED (plug-in evidence is not marked live): this score is not a recovery result'
        }
    }

    [PSCustomObject]@{
        Outcome  = $outcome
        Banner   = $banner
        ExitCode = $exitCode
        Evidence = $evidence
        Passed   = $passed
        Failed   = $failed
        Skipped  = $skipped
    }
}

Export-ModuleMember -Function @(
    'Assert-NotSourceCellRg'
    'New-StageResult'
    'Write-StageResult'
    'New-DrillRunId'
    'Test-MockPluginPath'
    'Get-StageEvidence'
    'Get-EvidenceAssessment'
    'ConvertTo-StageArtifact'
    'Remove-StageArtifact'
    'Get-PluginDataField'
    'Get-PluginDataCount'
    'Assert-PluginDidWork'
    'Assert-ChecksPassed'
    'Assert-WhatIfWithinTwin'
    'Get-DeploymentOutputValue'
    'Get-NativeStdoutText'
    'Get-DrillVerdict'
    'Get-ResultText'
)
