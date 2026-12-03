#Requires -Version 7.4

<#
.SYNOPSIS
    Reads Resiliency in Azure goal assignment posture from a confirmed, sanitized capture contract.

.DESCRIPTION
    The adapter is read-only. It validates the local capture against the closed schema before any Azure helper is imported or called. Until a
    valid capture is committed, normal runs return unavailable(shape-unconfirmed) and -Preflight returns the matching prerequisite row.

.PARAMETER Context
    The stage context.

.PARAMETER Options
    Optional capturePath, maxAssignments (1 to 20) and maxResources (1 to 500).

.PARAMETER Preflight
    Returns the capture prerequisite without reading Azure.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lib = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $lib 'StageModule.Common.psm1')

$script:ModuleId = 'resiliency-posture'
$script:ModuleClass = 'protection-posture'
$script:ModuleVersion = '1.0.0'
$script:CaptureSchema = Join-Path $PSScriptRoot '..' '..' 'schema' 'resiliency-capture.schema.json'
$script:DefaultCapture = Join-Path $PSScriptRoot 'resiliency-posture.capture.json'
$script:ReadProperties = @(
    'type'
    'provisioningState'
    'zonalResiliency'
    'highAvailability'
    'disasterRecovery'
    'attestation'
)
$script:AssignmentIdentityProperties = @('id', 'name')
$script:DefaultMaxAssignments = 5
$script:MaximumAssignments = 20
$script:DefaultMaxResources = 100
$script:MaximumResources = 500
$script:ResourcePageSize = 100
$script:ResourceTypePattern = '\A[A-Za-z][A-Za-z0-9.-]*(?:/[A-Za-z][A-Za-z0-9.-]*)+\z'
$script:AssignmentNamePattern = '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z'

function Get-ResiliencyMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $property) { $property.Value }
}

function Get-ResiliencyCapturePath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$Options)

    if (-not $Options.ContainsKey('capturePath')) { return $script:DefaultCapture }
    $path = $Options['capturePath']
    if ($path -isnot [string] -or [string]::IsNullOrWhiteSpace($path)) { return }
    $path
}

function Get-ResiliencyPathProblem {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ListPath,
        [Parameter(Mandatory)][string]$ResourcePath
    )

    if ($ListPath -cmatch '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}' -or
        $ResourcePath -cmatch '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') {
        return 'identifier-leak'
    }
    if ($ListPath -cmatch '(?:[0-9]{1,3}\.){3}[0-9]{1,3}' -or $ResourcePath -cmatch '(?:[0-9]{1,3}\.){3}[0-9]{1,3}') {
        return 'address-leak'
    }
    $listSegment = @($ListPath.Trim('/').Split('/') | Where-Object { $_.Length -gt 0 })
    if ($listSegment.Count -ne 3 -or
        $listSegment[0] -cne 'providers' -or
        $listSegment[1] -cne 'Microsoft.AzureResilienceManagement' -or
        $listSegment[2] -cne 'goalAssignments') {
        return 'list-path-shape'
    }
    $prefix = $ListPath + '/'
    if (-not $ResourcePath.StartsWith($prefix, [System.StringComparison]::Ordinal)) { return 'resource-path-prefix' }
    $resourceSegment = @($ResourcePath.Substring($prefix.Length).Split('/') | Where-Object { $_.Length -gt 0 })
    if ($resourceSegment.Count -ne 2) { return 'resource-path-shape' }
    if ($resourceSegment[0] -cnotmatch '\A\{[A-Za-z][A-Za-z0-9]*\}\z') { return 'resource-name-leak' }
    if ($resourceSegment[1] -cne 'goalResources') { return 'action-path' }
    return ''
}

function Get-ResiliencyCaptureShape {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Valid = $false; Reason = 'missing-capture'; Capture = $null }
    }
    if (-not (Test-Path -LiteralPath $script:CaptureSchema -PathType Leaf)) {
        return [pscustomobject]@{ Valid = $false; Reason = 'missing-schema'; Capture = $null }
    }
    try {
        $encoding = [System.Text.UTF8Encoding]::new($false, $true)
        $text = [System.IO.File]::ReadAllText($Path, $encoding)
        $schemaText = [System.IO.File]::ReadAllText($script:CaptureSchema, $encoding)
    }
    catch {
        return [pscustomobject]@{ Valid = $false; Reason = 'unreadable-capture'; Capture = $null }
    }
    if ($text -cmatch '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') {
        return [pscustomobject]@{ Valid = $false; Reason = 'identifier-leak'; Capture = $null }
    }
    if ($text -cmatch '(?:[0-9]{1,3}\.){3}[0-9]{1,3}') {
        return [pscustomobject]@{ Valid = $false; Reason = 'address-leak'; Capture = $null }
    }
    try {
        $isSchemaValid = Test-Json -Json $text -Schema $schemaText -ErrorAction Stop
        $capture = ConvertFrom-Json -InputObject $text -Depth 20 -ErrorAction Stop
    }
    catch {
        $isSchemaValid = $false
        $capture = $null
    }
    if (-not $isSchemaValid -or $null -eq $capture) {
        return [pscustomobject]@{ Valid = $false; Reason = 'invalid-capture'; Capture = $null }
    }

    $captureDate = [datetime]::MinValue
    $apiDate = [datetime]::MinValue
    $apiVersionDate = [string]$capture.apiVersion -replace '-preview$', ''
    if (-not [datetime]::TryParseExact([string]$capture.capturedOn, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$captureDate) -or
        -not [datetime]::TryParseExact($apiVersionDate, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$apiDate)) {
        return [pscustomobject]@{ Valid = $false; Reason = 'invalid-capture'; Capture = $null }
    }
    $pathProblem = Get-ResiliencyPathProblem -ListPath ([string]$capture.listPath) -ResourcePath ([string]$capture.resourcePath)
    if ($pathProblem.Length -gt 0) {
        return [pscustomobject]@{ Valid = $false; Reason = $pathProblem; Capture = $null }
    }
    $assignmentProperties = @((Get-ResiliencyMember -InputObject $capture.goalAssignment -Name 'properties'))
    if (@($script:AssignmentIdentityProperties | Where-Object { $_ -cin $assignmentProperties }).Count -eq 0) {
        return [pscustomobject]@{ Valid = $false; Reason = 'missing-assignment-properties'; Capture = $null }
    }
    $properties = @((Get-ResiliencyMember -InputObject $capture.goalResource -Name 'properties'))
    if (@($script:ReadProperties | Where-Object { $_ -cnotin $properties }).Count -gt 0) {
        return [pscustomobject]@{ Valid = $false; Reason = 'missing-read-properties'; Capture = $null }
    }
    [pscustomobject]@{ Valid = $true; Reason = ''; Capture = $capture }
}

function Get-ResiliencyLimit {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][hashtable]$Options,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][int]$Default,
        [Parameter(Mandatory)][int]$Maximum
    )

    $number = ConvertTo-ScanDouble -Value (Get-ResiliencyMember -InputObject $Options -Name $Name)
    if ($null -eq $number -or $number -lt 1 -or $number -gt $Maximum -or $number -ne [System.Math]::Floor($number)) { return $Default }
    [int]$number
}

function New-ResiliencyResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][hashtable]$Detail
    )

    $argument = @{
        Stage = 'protect'
        ModuleId = $script:ModuleId
        ModuleVersion = $script:ModuleVersion
        ModuleClass = $script:ModuleClass
        Maturity = 'planned'
        StartedAt = $StartedAt
        CompletedAt = [datetime]::UtcNow
        CoverageState = [string]$Detail.State
        Finding = @(Get-ResiliencyMember -InputObject $Detail -Name 'Finding')
        Measurement = @(Get-ResiliencyMember -InputObject $Detail -Name 'Measurement')
        Source = @((Get-ResiliencyMember -InputObject $Detail -Name 'Source'))
    }
    $reason = Get-ResiliencyMember -InputObject $Detail -Name 'Reason'
    $scope = Get-ResiliencyMember -InputObject $Detail -Name 'Scope'
    if ($null -ne $reason -and $reason.Length -gt 0) { $argument['Reason'] = [string]$reason }
    if ($null -ne $scope) { $argument['Scope'] = $scope }
    New-StageModuleResult @argument
}

function New-ResiliencyShapeResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][string]$Problem
    )

    $finding = [pscustomobject]@{
        id = 'resiliency-capture-' + $Problem
        severity = 'info'
        category = 'posture'
        title = "Resiliency capture shape problem: $Problem."
    }
    New-ResiliencyResult -StartedAt $StartedAt -Detail @{
        State = 'unavailable'
        Reason = 'shape-unconfirmed'
        Finding = @($finding)
    }
}

function Get-ResiliencyFailure {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if ($ErrorRecord.Exception -is [ScanDeadlineExceeded]) {
        return [pscustomobject]@{ State = 'unavailable'; Reason = 'timeout' }
    }
    if ($ErrorRecord.Exception -isnot [ScanAzRestFailed]) {
        return [pscustomobject]@{ State = 'unavailable'; Reason = 'engine-error' }
    }
    $exception = $ErrorRecord.Exception
    if ([string]$exception.StatusCode -in @('401', '403')) {
        return [pscustomobject]@{ State = 'unavailable'; Reason = 'role' }
    }
    $code = @([string]$exception.ServiceErrorCode) + @([string[]]$exception.InnerErrorCodes)
    if (@($code | Where-Object { $_ -cmatch 'MissingSubscriptionRegistration|ProviderNotRegistered|ResourceProviderNotRegistered' }).Count -gt 0) {
        return [pscustomobject]@{ State = 'not-applicable'; Reason = 'customer-config' }
    }
    [pscustomobject]@{ State = 'unavailable'; Reason = 'engine-error' }
}

function Get-ResiliencyValue {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Response)

    $value = Get-ResiliencyMember -InputObject $Response -Name 'value'
    if ($null -eq $value) { return @() }
    @($value)
}

function Get-ResiliencyAssignmentName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Assignment)

    $name = Get-ResiliencyMember -InputObject $Assignment -Name 'name'
    if ($name -isnot [string]) {
        $id = Get-ResiliencyMember -InputObject $Assignment -Name 'id'
        if ($id -is [string] -and $id.Length -gt 0) { $name = $id.TrimEnd('/').Split('/')[-1] }
    }
    if ($name -is [string] -and $name -cmatch $script:AssignmentNamePattern) { return $name }
    return ''
}

function Resolve-ResiliencyResourcePath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string]$AssignmentName
    )

    [regex]::Replace($Pattern, '\{[A-Za-z][A-Za-z0-9]*\}', $AssignmentName)
}

function New-ResiliencyFinding {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][int]$Index,
        [Parameter(Mandatory)][string]$ResourceType
    )

    [pscustomobject]@{
        id = 'resiliency-resource-type-{0:000}' -f $Index
        severity = 'info'
        category = 'posture'
        title = 'Resiliency resource type observed.'
        resourceRef = $ResourceType
        confidence = 1.0
    }
}

$started = [datetime]::UtcNow
$shape = Get-ResiliencyCaptureShape -Path (Get-ResiliencyCapturePath -Options $Options)
if (-not $shape.Valid) {
    if ($Preflight) {
        [pscustomobject]@{
            id = 'shape-unconfirmed'
            ok = $false
            kind = 'customer-config'
            message = "The Resiliency capture shape has a $($shape.Reason) problem."
            remediation = 'Run the owner-only Get-ResiliencyCapture.ps1, review and commit the sanitized capture, then rerun this preflight.'
        }
        return
    }
    New-ResiliencyShapeResult -StartedAt $started -Problem ([string]$shape.Reason)
    return
}

if ($Preflight) {
    [pscustomobject]@{
        id = 'shape-unconfirmed'
        ok = $true
        kind = 'customer-config'
        message = 'A valid, sanitized Resiliency API capture confirms the adapter shape.'
    }
    return
}

Import-Module (Join-Path $lib 'ScanEngine.Common.psm1')
$maxAssignments = Get-ResiliencyLimit -Options $Options -Name 'maxAssignments' -Default $script:DefaultMaxAssignments -Maximum $script:MaximumAssignments
$maxResources = Get-ResiliencyLimit -Options $Options -Name 'maxResources' -Default $script:DefaultMaxResources -Maximum $script:MaximumResources
$capture = $shape.Capture
$listUri = ([string]$capture.listPath) + '?api-version=' + ([string]$capture.apiVersion)

try {
    $assignmentResponse = Invoke-ScanAzRest -Context $Context -Uri $listUri -Method GET -UriParameter @{ '$top' = [string]$maxAssignments }
}
catch {
    $failure = Get-ResiliencyFailure -ErrorRecord $_
    New-ResiliencyResult -StartedAt $started -Detail @{ State = $failure.State; Reason = $failure.Reason }
    return
}

$assignmentValues = @(Get-ResiliencyValue -Response $assignmentResponse)
if ($assignmentValues.Count -eq 0) {
    New-ResiliencyResult -StartedAt $started -Detail @{ State = 'unavailable'; Reason = 'customer-config' }
    return
}
$skipped = [System.Math]::Max(0, $assignmentValues.Count - $maxAssignments)
$truncated = $skipped -gt 0 -or $null -ne (Get-ResiliencyMember -InputObject $assignmentResponse -Name 'nextLink')
if ($null -ne (Get-ResiliencyMember -InputObject $assignmentResponse -Name 'nextLink')) { $skipped = [System.Math]::Max(1, $skipped) }
$assignmentValues = @($assignmentValues | Select-Object -First $maxAssignments)
$resources = [System.Collections.Generic.List[object]]::new()

foreach ($assignment in $assignmentValues) {
    if ($resources.Count -ge $maxResources) {
        $truncated = $true
        $skipped = [System.Math]::Max(1, $skipped)
        break
    }
    $assignmentName = Get-ResiliencyAssignmentName -Assignment $assignment
    if ($assignmentName.Length -eq 0) {
        New-ResiliencyResult -StartedAt $started -Detail @{ State = 'unavailable'; Reason = 'engine-error' }
        return
    }
    $resourcePath = Resolve-ResiliencyResourcePath -Pattern ([string]$capture.resourcePath) -AssignmentName $assignmentName
    $remaining = $maxResources - $resources.Count
    $pageSize = [System.Math]::Min($script:ResourcePageSize, $remaining)
    $resourceUri = $resourcePath + '?api-version=' + ([string]$capture.apiVersion)
    try {
        $resourceResponse = Invoke-ScanAzRest -Context $Context -Uri $resourceUri -Method GET -UriParameter @{ '$top' = [string]$pageSize }
    }
    catch {
        $failure = Get-ResiliencyFailure -ErrorRecord $_
        New-ResiliencyResult -StartedAt $started -Detail @{ State = $failure.State; Reason = $failure.Reason }
        return
    }
    $resourceValues = @(Get-ResiliencyValue -Response $resourceResponse)
    $take = [System.Math]::Min($resourceValues.Count, $remaining)
    for ($resourceIndex = 0; $resourceIndex -lt $take; $resourceIndex++) { $resources.Add($resourceValues[$resourceIndex]) }
    $skipped = [System.Math]::Max($skipped, $resourceValues.Count - $take)
    if ($resourceValues.Count -gt $take -or $null -ne (Get-ResiliencyMember -InputObject $resourceResponse -Name 'nextLink')) {
        $truncated = $true
        $skipped = [System.Math]::Max(1, $skipped)
    }
}

$type = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
$invalidType = 0
foreach ($resource in $resources) {
    $resourceType = Get-ResiliencyMember -InputObject $resource -Name 'type'
    if ($resourceType -is [string] -and $resourceType.Length -le 256 -and $resourceType -cmatch $script:ResourceTypePattern) {
        [void]$type.Add($resourceType)
    }
    else { $invalidType++ }
}

$finding = [System.Collections.Generic.List[object]]::new()
$typeIndex = 0
foreach ($resourceType in $type) { $typeIndex++; $finding.Add((New-ResiliencyFinding -Index $typeIndex -ResourceType $resourceType)) }

$total = $resources.Count + $skipped
$state = if ($truncated -or $invalidType -gt 0) { 'partial' } else { 'complete' }
$detail = @{
    State = $state
    Scope = @{ unit = 'resiliency-item'; total = $total; inspected = $resources.Count - $invalidType; skipped = $skipped; timedOut = 0; failed = $invalidType }
    Finding = $finding.ToArray()
    Source = @('Microsoft.AzureResilienceManagement/' + [string]$capture.apiVersion)
}
if ($state -ceq 'partial') { $detail['Reason'] = $(if ($invalidType -gt 0) { 'engine-error' } else { 'customer-config' }) }
New-ResiliencyResult -StartedAt $started -Detail $detail
