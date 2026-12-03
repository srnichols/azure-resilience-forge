#Requires -Version 7.4

<#
.SYNOPSIS
    The two query wrappers of the Scan station: Azure Resource Graph and Log Analytics, over the one Azure door of the scan foundation.

.DESCRIPTION
    A scan module reads Resource Graph and Log Analytics only through these two functions, and they reach Azure only
    through Invoke-ScanAzRest (ScanEngine.Common.psm1): an argument array, a body that travels in a temporary file, a
    deadline that stops the call before az starts, typed fixed-template errors. Nothing here calls az, a REST cmdlet or
    an output cmdlet, so nothing here can log a token, a query text or an answer.

        Invoke-ScanAzGraph -Context <pscustomobject> -Query <string> [-SubscriptionId <string>]
            [-PageSize <1 to 1000, default 1000>] [-MaxPages <1 to 100, default 20>]
            Returns { Rows: object[]; Truncated: bool }. One POST per page; the skip token is followed; the query is scoped
            to exactly one subscription (-SubscriptionId, else Context.SubscriptionId) and is never sent without one; no
            page is requested after Context.DeadlineUtc, and the rows so far come back with Truncated set.

        Invoke-ScanLogQuery -Context <pscustomobject> -Query <string> [-Timespan <string>, default P1D] [-TableName <string>]
            Returns { Rows: object[]; Partial: bool }. The customer id of Context.WorkspaceResourceId is read once and
            cached; the KQL goes to Log Analytics with the audience https://api.loganalytics.io; every row is an object
            keyed by column name. A missing table is the typed error TableNotFound (see the function help) and nothing
            else is.

    Note on dates: Invoke-ScanAzRest parses the answer with ConvertFrom-Json, so a datetime column arrives as a [datetime].

    Each api-version, the audience and the code of a missing table are named constants at the top of the module. The
    module is ASCII, holds no GUID literal
    and exports two functions.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')

$script:ArmHost = 'https://management.azure.com'
$script:ResourceGraphApiVersion = '2022-10-01'
$script:WorkspaceApiVersion = '2026-03-01'
$script:LogAnalyticsResource = 'https://api.loganalytics.io'
# unverified: the code that Log Analytics reports for a table it does not have. A live read records the real one
# (wrapper.missingTableInnerErrorCodes) and this constant takes the recorded code if it differs.
$script:MissingTableInnerCode = 'SEM0100'
$script:MissingTableMessage = 'The table is not in the workspace.'
$script:WorkspaceIdCache = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)

function Get-QueryMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    # return ,$value hands an array back whole: without the comma the pipeline unrolls it, and an array of arrays (the
    # rows of a Log Analytics table) loses its outer level.
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Test-GuidText {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [string] -and [regex]::IsMatch($Value, '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Test-InnerCode {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Exception]$Exception)

    foreach ($code in @($Exception.InnerErrorCodes)) {
        if ([string]::Equals([string]$code, $script:MissingTableInnerCode, [System.StringComparison]::Ordinal)) { return $true }
    }
    $false
}

function Invoke-ScanAzGraph {
    <#
    .SYNOPSIS
        Runs one Azure Resource Graph query, page by page, scoped to one subscription.

    .DESCRIPTION
        Posts the query to the Resource Graph endpoint through Invoke-ScanAzRest, asking for objects (resultFormat
        objectArray) and the given page size, and follows $skipToken until the answer holds none. The query is never sent
        unscoped: a subscription id is needed, from -SubscriptionId or from Context.SubscriptionId, and a value that is
        not a subscription id raises an ArgumentException before any call. The deadline is the wrapper's: it refuses a
        call after Context.DeadlineUtc with ScanDeadlineExceeded before az starts, and this function reads that error as
        the end of the paging: the rows so far come back with Truncated set (with no row at all when the deadline had
        already passed). Any other failure of the wrapper (ScanAzRestFailed, ScanAzRestRefused) is rethrown unchanged.
        Do not put take or limit in a query that must page: Resource Graph then returns no skip token and says
        resultTruncated.

    .PARAMETER Context
        The ScanContext. SubscriptionId and DeadlineUtc are read when they exist.

    .PARAMETER Query
        The Kusto query text. It travels in the body file of the request, never in a command line, and is never logged.

    .PARAMETER SubscriptionId
        The one subscription to scope the query to. When it is not given, Context.SubscriptionId is used. An explicit
        empty value is refused.

    .PARAMETER PageSize
        Records per page, 1 to 1000 (the service maximum). Sent as $top.

    .PARAMETER MaxPages
        The most pages to ask for, 1 to 100; more than that is reported as Truncated.

    .OUTPUTS
        A [pscustomobject] with Rows (an array of objects, never $null) and Truncated (true when pages were not read, the
        deadline passed, or the service says resultTruncated).

    .EXAMPLE
        $result = Invoke-ScanAzGraph -Context $context -Query "securityresources | where type == 'microsoft.security/assessments'"
        if ($result.Truncated) { $coverage = 'partial' }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Query,
        [string]$SubscriptionId,
        [ValidateRange(1, 1000)][int]$PageSize = 1000,
        [ValidateRange(1, 100)][int]$MaxPages = 20
    )

    $subscription = if ($PSBoundParameters.ContainsKey('SubscriptionId')) { $SubscriptionId } else { Get-QueryMember -InputObject $Context -Name 'SubscriptionId' }
    if (-not (Test-GuidText -Value $subscription)) {
        throw [System.ArgumentException]::new('A Resource Graph query needs one subscription id: pass -SubscriptionId or set SubscriptionId on the context.', 'SubscriptionId')
    }

    $uri = '{0}/providers/Microsoft.ResourceGraph/resources?api-version={1}' -f $script:ArmHost, $script:ResourceGraphApiVersion
    $rows = [System.Collections.Generic.List[object]]::new()
    $truncated = $false
    $skipToken = ''
    $page = 0
    do {
        $page++
        $options = [ordered]@{ '$top' = $PageSize; resultFormat = 'objectArray' }
        if ($skipToken.Length -gt 0) { $options['$skipToken'] = $skipToken }
        $body = [ordered]@{ subscriptions = @($subscription); query = $Query; options = $options }
        try {
            $response = Invoke-ScanAzRest -Context $Context -Method POST -Uri $uri -Body $body
        }
        catch {
            if ($_.Exception -is [ScanDeadlineExceeded]) { $truncated = $true; break }
            throw
        }
        $data = Get-QueryMember -InputObject $response -Name 'data'
        foreach ($row in $data) { $rows.Add($row) }
        if ([string]::Equals([string](Get-QueryMember -InputObject $response -Name 'resultTruncated'), 'true', [System.StringComparison]::OrdinalIgnoreCase)) { $truncated = $true }
        $skipToken = [string](Get-QueryMember -InputObject $response -Name '$skipToken')
        if ($skipToken.Length -gt 0 -and $page -ge $MaxPages) { $truncated = $true; break }
    } while ($skipToken.Length -gt 0)

    [pscustomobject]@{ Rows = $rows.ToArray(); Truncated = $truncated }
}

function Get-WorkspaceCustomerId {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $resourceId = Get-QueryMember -InputObject $Context -Name 'WorkspaceResourceId'
    # Printable ASCII first, so that the case-insensitive match below cannot fold a non-ASCII letter into an ASCII one. The case is ignored through
    # RegexOptions.IgnoreCase with CultureInvariant and never through an inline (?i): an inline (?i) follows the current culture, and under tr-TR the
    # letters I and i are different letters, so every real workspace id (it spells OperationalInsights with capitals) would be refused.
    $shape = '\A/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/resourcegroups/[a-z0-9._-]{1,90}/providers/microsoft\.operationalinsights/workspaces/[a-z0-9][a-z0-9-]{2,61}[a-z0-9]\z'
    $shapeOptions = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if ($resourceId -isnot [string] -or -not [regex]::IsMatch($resourceId, '\A[\x21-\x7E]{1,512}\z') -or -not [regex]::IsMatch($resourceId, $shape, $shapeOptions)) {
        throw [System.ArgumentException]::new('The context needs a WorkspaceResourceId that is the resource id of a Log Analytics workspace.', 'Context')
    }
    $cached = $null
    if ($script:WorkspaceIdCache.TryGetValue($resourceId, [ref]$cached)) { return $cached }

    $workspace = Invoke-ScanAzRest -Context $Context -Method GET -Uri ('{0}{1}?api-version={2}' -f $script:ArmHost, $resourceId, $script:WorkspaceApiVersion)
    $customerId = Get-QueryMember -InputObject (Get-QueryMember -InputObject $workspace -Name 'properties') -Name 'customerId'
    if (-not (Test-GuidText -Value $customerId)) {
        throw [System.InvalidOperationException]::new('The workspace answer holds no customer id.')
    }
    $script:WorkspaceIdCache[$resourceId] = $customerId
    $customerId
}

function Test-TableMissing {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$TableName
    )

    try {
        $null = Invoke-ScanAzRest -Context $Context -Method POST -Uri $Uri -Resource $script:LogAnalyticsResource -Body ([ordered]@{ query = "$TableName | take 1"; timespan = 'P1D' })
        $false
    }
    catch {
        $_.Exception -is [ScanAzRestFailed] -and (Test-InnerCode -Exception $_.Exception)
    }
}

function Invoke-ScanLogQuery {
    <#
    .SYNOPSIS
        Runs one Log Analytics query over the workspace of the context and returns its rows as objects.

    .DESCRIPTION
        Reads the customer id of Context.WorkspaceResourceId once (cached per workspace id), then posts the query and the
        timespan to https://api.loganalytics.io/v1/workspaces/<customer id>/query with the audience
        https://api.loganalytics.io, through Invoke-ScanAzRest. The rows of the first table come back as objects keyed by
        column name; a column name that repeats gets its position appended. Partial is true when the service answered 200
        with an error object whose code is PartialError.

        A missing table. When -TableName is given, the query fails with ScanAzRestFailed whose InnerErrorCodes hold the
        missing-table code (SEM0100), and one probe query ("<TableName> | take 1", the same endpoint, the same audience)
        fails with that code too, the function throws the typed error TableNotFound: an ErrorRecord thrown with throw
        (FullyQualifiedErrorId exactly TableNotFound), category ObjectNotFound, TargetObject the table name and a fixed
        message. A missing column raises the same code, which is why the probe decides. Every other failure, with or
        without -TableName, is rethrown unchanged.

    .PARAMETER Context
        The ScanContext. WorkspaceResourceId is required and DeadlineUtc is honoured by the wrapper.

    .PARAMETER Query
        The KQL text. It travels in the body file of the request, never in a command line, and is never logged.

    .PARAMETER Timespan
        An ISO 8601 duration (P1D, PT6H) or interval (start/end), at most 100 characters. Default P1D.

    .PARAMETER TableName
        The one table that the query depends on, a plain name (letters, digits and underscores, starting with a letter).
        Only when it is given can a failure become TableNotFound.

    .OUTPUTS
        A [pscustomobject] with Rows (an array of objects, never $null) and Partial (bool).

    .EXAMPLE
        try { $result = Invoke-ScanLogQuery -Context $context -Query 'SecurityAlert | take 5' -TableName 'SecurityAlert' }
        catch { if ($_.FullyQualifiedErrorId -ceq 'TableNotFound') { $coverage = 'unavailable' } else { throw } }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Query,
        [ValidateScript({ $_ -cmatch '\A[0-9A-Za-z:.+\-/]{1,100}\z' }, ErrorMessage = 'The timespan must be an ISO 8601 duration or interval of at most 100 characters.')]
        [string]$Timespan = 'P1D',
        [ValidateScript({ $_ -cmatch '\A[A-Za-z][A-Za-z0-9_]{0,99}\z' }, ErrorMessage = 'The table name must be a plain name: letters, digits and underscores, starting with a letter.')]
        [string]$TableName
    )

    $customerId = Get-WorkspaceCustomerId -Context $Context
    $uri = '{0}/v1/workspaces/{1}/query' -f $script:LogAnalyticsResource, $customerId
    try {
        $response = Invoke-ScanAzRest -Context $Context -Method POST -Uri $uri -Resource $script:LogAnalyticsResource -Body ([ordered]@{ query = $Query; timespan = $Timespan })
    }
    catch {
        $failure = $_.Exception
        # Only a probe that fails with the same code makes it a missing table; a missing column, or any other failure, is rethrown unchanged.
        if ($PSBoundParameters.ContainsKey('TableName') -and $failure -is [ScanAzRestFailed] -and (Test-InnerCode -Exception $failure) -and (Test-TableMissing -Context $Context -Uri $uri -TableName $TableName)) {
            $notFound = [System.InvalidOperationException]::new($script:MissingTableMessage)
            throw [System.Management.Automation.ErrorRecord]::new($notFound, 'TableNotFound', [System.Management.Automation.ErrorCategory]::ObjectNotFound, $TableName)
        }
        throw
    }

    $tablesValue = Get-QueryMember -InputObject $response -Name 'tables'
    $tables = @()
    if ($null -ne $tablesValue) { $tables = @($tablesValue) }
    if ($tables.Count -eq 0) { throw [System.InvalidOperationException]::new('The Log Analytics answer holds no table.') }
    $table = $tables[0]
    $columnValues = Get-QueryMember -InputObject $table -Name 'columns'
    $rowValues = Get-QueryMember -InputObject $table -Name 'rows'
    if ($null -eq $columnValues -or $null -eq $rowValues) { throw [System.InvalidOperationException]::new('The Log Analytics table holds no columns or no rows member.') }

    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($column in $columnValues) {
        $name = [string](Get-QueryMember -InputObject $column -Name 'name')
        if ($names.Contains($name)) { $name = '{0}_{1}' -f $name, ($names.Count + 1) }
        $names.Add($name)
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $rowValues) {
        $item = [ordered]@{}
        for ($index = 0; $index -lt $names.Count; $index++) { $item[$names[$index]] = $row[$index] }
        $rows.Add([pscustomobject]$item)
    }
    $code = Get-QueryMember -InputObject (Get-QueryMember -InputObject $response -Name 'error') -Name 'code'
    [pscustomobject]@{ Rows = $rows.ToArray(); Partial = [string]::Equals([string]$code, 'PartialError', [System.StringComparison]::Ordinal) }
}

Export-ModuleMember -Function Invoke-ScanAzGraph, Invoke-ScanLogQuery
