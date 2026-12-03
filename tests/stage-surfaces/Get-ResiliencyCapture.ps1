#Requires -Version 7.4

<#
.SYNOPSIS
    Captures a sanitized Resiliency in Azure shape summary for owner review.

.DESCRIPTION
    This owner-run script reads at most five goal assignments by default and at most five hundred goal resources. It keeps only counts, property
    names, request patterns, the API version and status classes. Raw service answers are never written. The script is intentionally not part of a
    default harness and may be run only after the owner reviews the exact request patterns shown by -WhatIf.

.PARAMETER OutFile
    The sanitized capture file. The default is the owner-only capture path beside the adapter.

.PARAMETER MaxAssignments
    The assignment cap, from 1 through 20.

.PARAMETER Force
    Permits replacing an existing output file after the caller has reviewed it.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateNotNullOrEmpty()][string]$OutFile = (Join-Path $PSScriptRoot '..' '..' 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'resiliency-posture.capture.json'),
    [ValidateRange(1, 20)][int]$MaxAssignments = 5,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..' 'core-security' '_common.ps1')
Import-Module (Join-Path $PSScriptRoot '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1')

$script:ApiVersion = '2026-08-31-preview'
$script:ListPath = '/providers/Microsoft.AzureResilienceManagement/goalAssignments'
$script:ResourcePath = '/providers/Microsoft.AzureResilienceManagement/goalAssignments/{goalAssignmentName}/goalResources'
$script:ResourcePageSize = 100
$script:MaximumResources = 500
$script:MaximumResourcePages = 10
$script:SchemaPath = Join-Path $PSScriptRoot '..' '..' 'src' 'scripts' 'dr-pipeline' 'schema' 'resiliency-capture.schema.json'
$script:DevResourceGroupMarker = '/resourceGroups/rg-forge-'
$script:AssignmentPropertyName = @('id', 'name', 'properties', 'scope', 'goalDefinitionIds')
$script:ResourcePropertyName = @('id', 'name', 'type', 'properties', 'provisioningState', 'zonalResiliency', 'highAvailability', 'disasterRecovery', 'attestation')

function Get-CaptureMember {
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

function Add-CapturePropertyName {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Name,
        [Parameter(Mandatory)][string[]]$Allowed
    )

    if ($null -eq $InputObject) { return }
    $rootName = if ($InputObject -is [System.Collections.IDictionary]) {
        @($InputObject.Keys | ForEach-Object { [string]$_ })
    }
    else { @($InputObject.PSObject.Properties | ForEach-Object { $_.Name }) }
    foreach ($candidate in $rootName) {
        if ($candidate -cin $Allowed) { [void]$Name.Add($candidate) }
    }

    $properties = Get-CaptureMember -InputObject $InputObject -Name 'properties'
    if ($null -eq $properties) { return }
    $propertyName = if ($properties -is [System.Collections.IDictionary]) {
        @($properties.Keys | ForEach-Object { [string]$_ })
    }
    else { @($properties.PSObject.Properties | ForEach-Object { $_.Name }) }
    foreach ($candidate in $propertyName) {
        if ($candidate -cin $Allowed) { [void]$Name.Add($candidate) }
    }
}

function Get-CaptureValue {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Response)

    $value = Get-CaptureMember -InputObject $Response -Name 'value'
    if ($null -eq $value) { return @() }
    @($value)
}

function Get-CaptureStatusClass {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $failure = $ErrorRecord.Exception
    if ($failure -is [ScanAzRestFailed] -and [string]$failure.StatusCode -in @('401', '403')) { return 'denied' }
    'other'
}

function Get-CaptureAssignmentName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Assignment)

    $name = Get-CaptureMember -InputObject $Assignment -Name 'name'
    if ($name -isnot [string] -or $name.Length -eq 0) {
        $id = Get-CaptureMember -InputObject $Assignment -Name 'id'
        if ($id -is [string] -and $id.Length -gt 0) { $name = $id.TrimEnd('/').Split('/')[-1] }
    }
    if ($name -is [string] -and $name -cmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z') { return $name }
    return ''
}

function Get-CaptureSkipToken {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$NextLink)

    if ($NextLink -isnot [string] -or $NextLink.Length -eq 0) { return '' }
    $question = $NextLink.IndexOf('?', [System.StringComparison]::Ordinal)
    if ($question -lt 0) { return '' }
    foreach ($pair in $NextLink.Substring($question + 1).Split('&')) {
        $equals = $pair.IndexOf('=', [System.StringComparison]::Ordinal)
        if ($equals -lt 1) { continue }
        $name = [System.Uri]::UnescapeDataString($pair.Substring(0, $equals))
        if ($name -in @('$skipToken', '$skiptoken')) {
            return [System.Uri]::UnescapeDataString($pair.Substring($equals + 1))
        }
    }
    return ''
}

function Get-CapturePropertyList {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Name)

    [string[]]@($Name | Sort-Object -CaseSensitive | Select-Object -First 64)
}

$listUri = $script:ListPath + '?api-version=' + $script:ApiVersion
Write-Output ('GET ' + $listUri)
Write-Output ('GET ' + $script:ResourcePath + '?api-version=' + $script:ApiVersion)
if ($WhatIfPreference) { return }

$outputPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutFile)
if ((Test-Path -LiteralPath $outputPath -PathType Leaf) -and -not $Force) {
    throw [System.InvalidOperationException]::new('The capture output already exists; use -Force only after owner review.')
}
if (-not $PSCmdlet.ShouldProcess($outputPath, 'Capture and write the sanitized Resiliency shape summary')) { return }

$context = [pscustomobject]@{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(20) }
$assignmentProperties = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$resourceProperties = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$status = [ordered]@{ ok = 0; denied = 0; other = 0 }
$assignments = @()
$resourcesRead = 0
$devOwned = 0

try {
    $assignmentAnswer = Invoke-ScanAzRest -Context $context -Uri $listUri -Method GET -UriParameter @{ '$top' = [string]$MaxAssignments }
    $status.ok++
    $assignments = @(Get-CaptureValue -Response $assignmentAnswer | Select-Object -First $MaxAssignments)
    foreach ($assignment in $assignments) {
        Add-CapturePropertyName -InputObject $assignment -Name $assignmentProperties -Allowed $script:AssignmentPropertyName
    }
}
catch {
    $status[(Get-CaptureStatusClass -ErrorRecord $_)]++
}

foreach ($assignment in $assignments) {
    if ($resourcesRead -ge $script:MaximumResources) { break }
    $assignmentName = Get-CaptureAssignmentName -Assignment $assignment
    if ($assignmentName.Length -eq 0) { $status.other++; continue }
    $resourceUri = ([string]$script:ResourcePath).Replace('{goalAssignmentName}', $assignmentName) + '?api-version=' + $script:ApiVersion
    $skipToken = ''
    $resourcePages = 0
    $seenToken = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    while ($resourcesRead -lt $script:MaximumResources -and $resourcePages -lt $script:MaximumResourcePages) {
        $pageSize = [System.Math]::Min($script:ResourcePageSize, $script:MaximumResources - $resourcesRead)
        $parameter = @{ '$top' = [string]$pageSize }
        if ($skipToken.Length -gt 0) { $parameter['$skipToken'] = $skipToken }
        try {
            $resourceAnswer = Invoke-ScanAzRest -Context $context -Uri $resourceUri -Method GET -UriParameter $parameter
            $resourcePages++
            $status.ok++
        }
        catch {
            $status[(Get-CaptureStatusClass -ErrorRecord $_)]++
            break
        }
        $page = @(Get-CaptureValue -Response $resourceAnswer)
        foreach ($resource in $page) {
            if ($resourcesRead -ge $script:MaximumResources) { break }
            Add-CapturePropertyName -InputObject $resource -Name $resourceProperties -Allowed $script:ResourcePropertyName
            $resourcesRead++
            $id = Get-CaptureMember -InputObject $resource -Name 'id'
            if ($id -is [string] -and $id.IndexOf($script:DevResourceGroupMarker, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $devOwned++ }
        }
        $nextToken = Get-CaptureSkipToken -NextLink (Get-CaptureMember -InputObject $resourceAnswer -Name 'nextLink')
        if ($nextToken.Length -eq 0 -or -not $seenToken.Add($nextToken)) { break }
        $skipToken = $nextToken
    }
}

$summary = [ordered]@{
    schemaVersion = '1.0'
    capturedOn = [datetime]::UtcNow.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
    apiVersion = $script:ApiVersion
    listPath = $script:ListPath
    resourcePath = $script:ResourcePath
    goalAssignment = [ordered]@{
        count = $assignments.Count
        properties = @(Get-CapturePropertyList -Name $assignmentProperties)
    }
    goalResource = [ordered]@{
        count = $resourcesRead
        devOwnedCount = $devOwned
        properties = @(Get-CapturePropertyList -Name $resourceProperties)
    }
    statusClasses = [pscustomobject]$status
}
$json = ConvertTo-Json -InputObject $summary -Depth 20
$sanitized = ConvertTo-RedactedFixture -Text $json
if (-not (Test-Json -Json $sanitized -Schema ([System.IO.File]::ReadAllText($script:SchemaPath, [System.Text.UTF8Encoding]::new($false, $true))) -ErrorAction Stop)) {
    throw [System.InvalidOperationException]::new('The sanitized Resiliency capture does not satisfy its schema.')
}

$parent = [System.IO.Path]::GetDirectoryName($outputPath)
if (-not [string]::IsNullOrEmpty($parent)) { $null = [System.IO.Directory]::CreateDirectory($parent) }
[System.IO.File]::WriteAllText($outputPath, $sanitized, [System.Text.UTF8Encoding]::new($false))
$outputPath
