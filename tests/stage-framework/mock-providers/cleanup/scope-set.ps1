# Mock cleanup handler of the kind scope-set (tests only): the scope-level ref pattern for a call whose created resources
# get service-chosen names (the Azure Backup restored disks). The ref is for the target group: its resourceId is the group id, its proof holds
# requestedAt (an ISO 8601 UTC instant, recorded before the call) and jobId (added afterwards). The handler removes only the resources that the job
# lists, only those in the group of the ref and created at or after requestedAt, one by one through Invoke-CleanupDelete: never the group and
# never another resource of it. A ref with no jobId is skipped (no-job-id). The job is a resource of the fake ARM
# (/subscriptions/<id>/providers/Forge.Test/jobs/<jobId>, properties.resources lists ids). The file holds only functions.

function Add-ScopeSetCleanupSpyRecord {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $spy = [System.AppContext]::GetData('ForgeCleanupSpy')
    if ($null -ne $spy) { $null = $spy.Add($Text) }
}

function Get-ScopeSetApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    '2024-01-01'
}

function Get-ScopeSetProofValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][string]$Name
    )

    foreach ($property in $Ref.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return $property.Value }
    }
    $null
}

function ConvertTo-ScopeSetInstant {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -isnot [string]) { return $null }
    $parsed = [datetime]::MinValue
    $formats = [string[]]@("yyyy-MM-dd'T'HH:mm:ss'Z'", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'")
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParseExact($Value, $formats, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed }
    $null
}

function Test-ScopeSetProvenance {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The pinned signature of a handler has Ref and Context.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Add-ScopeSetCleanupSpyRecord -Text "Test:$($Ref.resourceId)"
    $jobId = Get-ScopeSetProofValue -Ref $Ref -Name 'jobId'
    if ($jobId -isnot [string] -or [string]::IsNullOrEmpty($jobId)) { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'no-job-id' } }
    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
}

function Remove-ScopeSetResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
    Add-ScopeSetCleanupSpyRecord -Text "Remove:$($Ref.resourceId)"
    $jobId = Get-ScopeSetProofValue -Ref $Ref -Name 'jobId'
    $requestedAt = ConvertTo-ScopeSetInstant -Value (Get-ScopeSetProofValue -Ref $Ref -Name 'requestedAt')
    if ($jobId -isnot [string] -or [string]::IsNullOrEmpty($jobId) -or $null -eq $requestedAt) {
        throw [System.InvalidOperationException]::new('The scope-level ref carries no jobId or no usable requestedAt, so nothing was removed.')
    }
    $groupId = ([string]$Ref.resourceId).TrimEnd('/')
    $subscriptionId = $groupId.Split('/')[2]
    $apiVersion = Get-ScopeSetApiVersion
    $job = Invoke-ScanAzRest -Context $Context -Uri ('/subscriptions/{0}/providers/Forge.Test/jobs/{1}?api-version={2}' -f $subscriptionId, $jobId, $apiVersion)
    $removed = 0
    foreach ($id in @($job.properties.resources)) {
        if ($id -isnot [string] -or -not $id.StartsWith($groupId + '/providers/', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        try { $resource = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $id, $apiVersion) }
        catch {
            if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { continue }
            throw
        }
        $createdAt = ConvertTo-ScopeSetInstant -Value $resource.systemData.createdAt
        if ($null -eq $createdAt -or $createdAt -lt $requestedAt) { continue }
        $answer = Invoke-CleanupDelete -ResourceId $id -ApiVersion $apiVersion -Context $Context
        if ([string]::Equals([string]$answer.state, 'removed', [System.StringComparison]::Ordinal)) { $removed++ }
    }
    if ($removed -gt 0) { return [pscustomobject]@{ state = 'removed'; reason = 'job-resources-removed' } }
    [pscustomobject]@{ state = 'skipped'; reason = 'nothing-to-remove' }
}
