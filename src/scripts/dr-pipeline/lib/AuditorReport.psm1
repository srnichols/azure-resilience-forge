#Requires -Version 7.4

<#!
.SYNOPSIS
    Renders the print-friendly auditor report from one evidence Run.

.DESCRIPTION
    New-AuditorReport replaces fixed tokens in the data-only HTML template after encoding
    every run value. Invoke-AuditorReport builds the Run from the artifacts directory,
    writes evidence/work/report.html once and returns one stage-module result. It never states
    seal state; Test-EvidenceBundle remains the authority.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'EvidenceCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'EvidenceBundle.psm1')
Import-Module (Join-Path $PSScriptRoot 'ComplianceMapping.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

$script:AuditorModuleId = 'auditor-report'
$script:AuditorModuleVersion = '1.0.0'
$script:AuditorModuleStage = 'score'
$script:AuditorModuleClass = 'evidence-exporter'
$script:AuditorModuleMaturity = 'ga'
$script:AuditorArtifactPath = 'evidence/work/report.html'
$script:AuditorUtf8 = [System.Text.UTF8Encoding]::new($false)
$script:AuditorToken = [string[]]@('{{scope}}', '{{recovery}}', '{{evidence}}', '{{findings}}', '{{cost}}', '{{remediation}}', '{{mappings}}')

function Get-AuditorMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in @($InputObject.Keys)) {
            if ([string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $InputObject[$key] }
        }
        return $null
    }
    $property = @($InputObject.PSObject.Properties | Where-Object { [string]::Equals($_.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
    if ($property.Count -eq 0) { return $null }
    $property[0].Value
}

function ConvertTo-AuditorHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    [System.Net.WebUtility]::HtmlEncode([System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture))
}

function New-AuditorCell {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds one HTML table-cell string in memory.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    '<td>' + (ConvertTo-AuditorHtml -Value $Value) + '</td>'
}

function Get-AuditorModuleId {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Result)

    $module = Get-AuditorMember -InputObject $Result -Name 'module'
    $engine = Get-AuditorMember -InputObject $Result -Name 'engine'
    $id = Get-AuditorMember -InputObject $module -Name 'id'
    if ([string]::IsNullOrWhiteSpace([string]$id)) { $id = Get-AuditorMember -InputObject $engine -Name 'id' }
    [string]$id
}

function Get-AuditorScopeHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Run)

    $row = @(
        [ordered]@{ Label = 'Run'; Value = (Get-AuditorMember -InputObject $Run -Name 'Id') }
        [ordered]@{ Label = 'Manifest'; Value = (Get-AuditorMember -InputObject $Run -Name 'ManifestName') }
        [ordered]@{ Label = 'CELL type'; Value = (Get-AuditorMember -InputObject $Run -Name 'CellType') }
        [ordered]@{ Label = 'Started'; Value = (Get-AuditorMember -InputObject $Run -Name 'StartedAt') }
        [ordered]@{ Label = 'Completed'; Value = (Get-AuditorMember -InputObject $Run -Name 'CompletedAt') }
    )
    $body = [System.Text.StringBuilder]::new()
    [void]$body.Append('<table><thead><tr><th scope="col">Scope item</th><th scope="col">Value</th></tr></thead><tbody>')
    foreach ($item in $row) {
        [void]$body.Append('<tr>')
        [void]$body.Append((New-AuditorCell -Value $item.Label))
        [void]$body.Append((New-AuditorCell -Value $item.Value))
        [void]$body.Append('</tr>')
    }
    [void]$body.Append('</tbody></table>')
    $body.ToString()
}

function Get-AuditorRecoveryRow {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][object]$Run)

    $measured = Get-AuditorMember -InputObject $Run -Name 'Measured'
    $comparison = [object[]]@(Get-AuditorMember -InputObject $measured -Name 'comparison')
    $foundMetric = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $comparison) {
        $metric = [string](Get-AuditorMember -InputObject $entry -Name 'metric')
        if ($metric.Length -gt 0) { [void]$foundMetric.Add($metric) }
        $rows.Add([pscustomobject][ordered]@{
                Metric = $metric
                MeasuredSeconds = (Get-AuditorMember -InputObject $entry -Name 'valueSeconds')
                TargetSeconds = (Get-AuditorMember -InputObject $entry -Name 'targetSeconds')
                Verdict = (Get-AuditorMember -InputObject $entry -Name 'verdict')
                Source = (Get-AuditorMember -InputObject $entry -Name 'source')
                Confidence = (Get-AuditorMember -InputObject $entry -Name 'confidence')
            })
    }
    foreach ($metric in @('rto', 'rpo')) {
        if ($foundMetric.Contains($metric)) { continue }
        $rows.Add([pscustomobject][ordered]@{
                Metric = $metric
                MeasuredSeconds = $null
                TargetSeconds = $null
                Verdict = 'unknown'
                Source = 'none'
                Confidence = 'none'
            })
    }
    $rows.ToArray()
}

function Get-AuditorRecoveryHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Run)

    $body = [System.Text.StringBuilder]::new()
    [void]$body.Append('<table><thead><tr><th scope="col">Metric</th><th scope="col">Measured seconds</th><th scope="col">Target seconds</th><th scope="col">Verdict</th><th scope="col">Source</th><th scope="col">Confidence</th></tr></thead><tbody>')
    foreach ($row in @(Get-AuditorRecoveryRow -Run $Run)) {
        $verdict = [string]$row.Verdict
        if ($verdict -cnotin @('met', 'missed')) { $verdict = 'unknown' }
        [void]$body.Append('<tr>')
        foreach ($value in @($row.Metric, $row.MeasuredSeconds, $row.TargetSeconds, $verdict, $row.Source, $row.Confidence)) {
            [void]$body.Append((New-AuditorCell -Value $value))
        }
        [void]$body.Append('</tr>')
    }
    [void]$body.Append('</tbody></table>')
    $body.ToString()
}

function Get-AuditorEvidenceHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Run)

    $body = [System.Text.StringBuilder]::new()
    [void]$body.Append('<table><thead><tr><th scope="col">Artifact</th><th scope="col">SHA-256 prefix</th><th scope="col">State</th></tr></thead><tbody>')
    foreach ($result in @(Get-AuditorMember -InputObject $Run -Name 'Results')) {
        $stage = [string](Get-AuditorMember -InputObject $result -Name 'stage')
        if ([string]::IsNullOrWhiteSpace($stage)) { $stage = 'scan' }
        $id = Get-AuditorModuleId -Result $result
        $path = 'results/' + $stage + '-' + $id + '.json'
        $projected = ConvertTo-EvidenceResult -Result $result
        $hash = Get-EvidenceHash -InputObject $projected
        [void]$body.Append('<tr>')
        [void]$body.Append((New-AuditorCell -Value $path))
        [void]$body.Append((New-AuditorCell -Value $hash.Substring(0, 12)))
        [void]$body.Append((New-AuditorCell -Value 'bundle artifact'))
        [void]$body.Append('</tr>')
    }
    foreach ($artifact in @(Get-AuditorMember -InputObject $Run -Name 'Artifacts')) {
        $path = [string](Get-AuditorMember -InputObject $artifact -Name 'Path')
        $sourcePath = [string](Get-AuditorMember -InputObject $artifact -Name 'SourcePath')
        $hash = if ([System.IO.File]::Exists($sourcePath)) { (Get-EvidenceHash -Path $sourcePath).Substring(0, 12) } else { 'pending' }
        [void]$body.Append('<tr>')
        [void]$body.Append((New-AuditorCell -Value $path))
        [void]$body.Append((New-AuditorCell -Value $hash))
        [void]$body.Append((New-AuditorCell -Value 'work artifact'))
        [void]$body.Append('</tr>')
    }
    [void]$body.Append('</tbody></table>')
    $body.ToString()
}

function Get-AuditorFinding {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][object]$Run)

    $finding = [System.Collections.Generic.List[object]]::new()
    foreach ($result in @(Get-AuditorMember -InputObject $Run -Name 'Results')) {
        foreach ($item in @(Get-AuditorMember -InputObject $result -Name 'findings')) {
            $finding.Add($item)
        }
    }
    $finding.ToArray()
}

function Get-AuditorFindingHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Run)

    $findings = @(Get-AuditorFinding -Run $Run)
    if ($findings.Count -eq 0) { return '<p>No findings were recorded.</p>' }
    $body = [System.Text.StringBuilder]::new()
    [void]$body.Append('<table><thead><tr><th scope="col">Severity</th><th scope="col">Finding</th><th scope="col">Evidence</th></tr></thead><tbody>')
    foreach ($finding in $findings) {
        [void]$body.Append('<tr>')
        [void]$body.Append((New-AuditorCell -Value (Get-AuditorMember -InputObject $finding -Name 'severity')))
        [void]$body.Append((New-AuditorCell -Value (Get-AuditorMember -InputObject $finding -Name 'title')))
        [void]$body.Append((New-AuditorCell -Value (Get-AuditorMember -InputObject $finding -Name 'evidenceRef')))
        [void]$body.Append('</tr>')
    }
    [void]$body.Append('</tbody></table>')
    $body.ToString()
}

function Get-AuditorCostHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Run)

    $costValue = $null
    foreach ($result in @(Get-AuditorMember -InputObject $Run -Name 'Results')) {
        $cost = Get-AuditorMember -InputObject $result -Name 'cost'
        $measured = Get-AuditorMember -InputObject $cost -Name 'measuredUsd'
        $estimated = Get-AuditorMember -InputObject $cost -Name 'estimatedUsd'
        if ($null -ne $measured) { $costValue = [double]$measured; break }
        if ($null -eq $costValue -and $null -ne $estimated) { $costValue = [double]$estimated }
    }
    if ($null -eq $costValue) { return '<p>Billing is pending while metered cost is unavailable.</p>' }
    '<p>Recorded cost: USD ' + (ConvertTo-AuditorHtml -Value ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', $costValue))) + '.</p>'
}

function Get-AuditorRemediationHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Run)

    $remediation = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($finding in @(Get-AuditorFinding -Run $Run)) {
        $text = [string](Get-AuditorMember -InputObject $finding -Name 'remediation')
        if (-not [string]::IsNullOrWhiteSpace($text)) { [void]$remediation.Add($text) }
    }
    if ($remediation.Count -eq 0) { return '<p>No remediation was recorded.</p>' }
    $ordered = [string[]]$remediation
    [System.Array]::Sort($ordered, [System.StringComparer]::Ordinal)
    '<ul>' + (($ordered | ForEach-Object { '<li>' + (ConvertTo-AuditorHtml -Value $_) + '</li>' }) -join '') + '</ul>'
}

function Get-AuditorMappingHtml {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Run)

    $mapping = @(Get-AuditorMember -InputObject $Run -Name 'Mappings')
    if ($mapping.Count -eq 0) { return '<p>No framework mapping was recorded.</p>' }
    $body = [System.Text.StringBuilder]::new()
    [void]$body.Append('<table><thead><tr><th scope="col">Framework</th><th scope="col">Microsoft source</th><th scope="col">Controls</th><th scope="col">Note</th></tr></thead><tbody>')
    foreach ($item in $mapping) {
        $source = if ([bool](Get-AuditorMember -InputObject $item -Name 'microsoftSource')) { 'available' } else { 'not available' }
        [void]$body.Append('<tr>')
        foreach ($value in @(
                (Get-AuditorMember -InputObject $item -Name 'label')
                $source
                @((Get-AuditorMember -InputObject $item -Name 'controls')).Count
                (Get-AuditorMember -InputObject $item -Name 'note')
            )) { [void]$body.Append((New-AuditorCell -Value $value)) }
        [void]$body.Append('</tr>')
    }
    [void]$body.Append('</tbody></table>')
    $body.ToString()
}

function New-AuditorReport {
    <#!
    .SYNOPSIS
        Renders one report file from a Run and the local HTML template.
    #>
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][object]$Run,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TemplatePath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OutPath
    )

    $templateFull = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($TemplatePath)
    $outputFull = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutPath)
    if (-not [System.IO.File]::Exists($templateFull)) { throw [System.IO.FileNotFoundException]::new('The auditor report template does not exist.') }
    if ([System.IO.File]::Exists($outputFull)) { throw [System.IO.IOException]::new('The auditor report already exists; reports are never overwritten.') }

    $template = [System.IO.File]::ReadAllText($templateFull, [System.Text.UTF8Encoding]::new($false, $true))
    if ([regex]::IsMatch($template, '<script(?:\s|>)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { throw [System.InvalidDataException]::new('The auditor report template contains script markup.') }
    if ([regex]::IsMatch($template, '(?:src|href)\s*=\s*["'']https?://', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { throw [System.InvalidDataException]::new('The auditor report template contains an external resource.') }
    foreach ($token in $script:AuditorToken) {
        if ($template.Split($token).Count -ne 2) { throw [System.InvalidDataException]::new('The auditor report template token set is incomplete.') }
    }

    $replacement = [ordered]@{
        '{{scope}}' = (Get-AuditorScopeHtml -Run $Run)
        '{{recovery}}' = (Get-AuditorRecoveryHtml -Run $Run)
        '{{evidence}}' = (Get-AuditorEvidenceHtml -Run $Run)
        '{{findings}}' = (Get-AuditorFindingHtml -Run $Run)
        '{{cost}}' = (Get-AuditorCostHtml -Run $Run)
        '{{remediation}}' = (Get-AuditorRemediationHtml -Run $Run)
        '{{mappings}}' = (Get-AuditorMappingHtml -Run $Run)
    }
    $html = $template
    foreach ($token in $replacement.Keys) { $html = $html.Replace([string]$token, [string]$replacement[$token]) }
    $null = Test-ComplianceWording -Text $html
    $bytes = $script:AuditorUtf8.GetBytes($html)
    if (-not $PSCmdlet.ShouldProcess($outputFull, 'Create the auditor report')) { return }

    $parent = [System.IO.Path]::GetDirectoryName($outputFull)
    [void][System.IO.Directory]::CreateDirectory($parent)
    $temporary = $outputFull + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [System.IO.File]::WriteAllBytes($temporary, $bytes)
        [System.IO.File]::Move($temporary, $outputFull, $false)
    }
    catch {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
        throw
    }
    [pscustomobject][ordered]@{ path = $outputFull; sha256 = (Get-EvidenceHash -Bytes $bytes); bytes = [long]$bytes.Length }
}

function Get-AuditorNow {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow
}

function New-AuditorModuleResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds a stage-module result in memory.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'unavailable', 'not-applicable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [object[]]$Finding = @(),
        [string]$ArtifactPath
    )

    $completed = Get-AuditorNow
    if ($completed -lt $Started) { $completed = $Started }
    $argument = @{
        Stage = $script:AuditorModuleStage
        ModuleId = $script:AuditorModuleId
        ModuleVersion = $script:AuditorModuleVersion
        ModuleClass = $script:AuditorModuleClass
        Maturity = $script:AuditorModuleMaturity
        StartedAt = $Started
        CompletedAt = $completed
        CoverageState = $State
        Finding = $Finding
    }
    if ($State -ceq 'complete') { $argument['Scope'] = @{ unit = 'report'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } }
    if (-not [string]::IsNullOrEmpty($Reason)) { $argument['Reason'] = $Reason }
    if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $argument['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @argument
}

function Invoke-AuditorReport {
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    $directory = [string](Get-AuditorMember -InputObject $Context -Name 'ArtifactsDir')
    $problem = if ($Options.Count -gt 0) { 'The module takes no option.' }
    elseif ([string]::IsNullOrWhiteSpace($directory) -or -not [System.IO.Directory]::Exists($directory)) { 'The context names no artifacts folder that exists.' }
    else { $null }
    if ($Preflight) {
        $row = [ordered]@{ id = 'customer-config'; ok = ($null -eq $problem); kind = 'customer-config'; message = $(if ($null -eq $problem) { 'The auditor report inputs are ready.' } else { $problem }) }
        if ($null -ne $problem) { $row['remediation'] = 'Give the stage context an existing artifacts folder and no auditor-report option.' }
        return [pscustomobject]$row
    }

    $started = Get-AuditorNow
    if ($null -ne $problem) { return (New-AuditorModuleResult -Started $started -State unavailable -Reason customer-config) }
    $target = Get-EvidencePath -Name ReportFile -BaseDirectory (Get-EvidencePath -Name WorkDirectory -BaseDirectory $directory)
    if ([System.IO.File]::Exists($target)) { return (New-AuditorModuleResult -Started $started -State unavailable -Reason customer-config) }
    try {
        $run = Get-EvidenceRun -ArtifactsDir $directory -Context $Context
        if (@($run['Results']).Count -eq 0) { return (New-AuditorModuleResult -Started $started -State unavailable -Reason customer-config) }
        $templatePath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'catalog', 'evidence-templates', 'auditor-report.html'))
        $written = New-AuditorReport -Run $run -TemplatePath $templatePath -OutPath $target -WhatIf:$WhatIfPreference
    }
    catch {
        $finding = [ordered]@{ id = 'auditor-report-refused'; severity = 'info'; category = 'compliance'; title = 'The auditor report was not written because its input or template was refused.' }
        return (New-AuditorModuleResult -Started $started -State unavailable -Reason engine-error -Finding @($finding))
    }
    if ($null -eq $written) { return (New-AuditorModuleResult -Started $started -State not-applicable -Reason whatif) }
    $finding = [ordered]@{ id = 'auditor-report-written'; severity = 'info'; category = 'compliance'; title = 'The auditor report was rendered from recorded evidence.'; evidenceRef = $script:AuditorArtifactPath }
    New-AuditorModuleResult -Started $started -State complete -Finding @($finding) -ArtifactPath $script:AuditorArtifactPath
}

Export-ModuleMember -Function New-AuditorReport, Invoke-AuditorReport
