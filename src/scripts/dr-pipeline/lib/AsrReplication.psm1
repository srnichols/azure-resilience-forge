#Requires -Version 7.4

<#
.SYNOPSIS
    The Azure Site Recovery client of the replication providers: the only copy of the REST paths, the job polling,
    the pending-job proof and the replication RPO measurement.

.DESCRIPTION
    Every call goes through Invoke-ScanAzRest (ScanEngine.Common.psm1), the one Azure door of the scan foundation. That wrapper returns the parsed body and nothing
    else: it exposes no response header and no status of a 202, so no function here polls an operation URL and none takes a job id from a
    header. A job id is only ever confirmed from the protected item: after an accepted request the item is read again until its current scenario
    names a job, is the expected scenario and started no earlier than the request less $AsrClockSkewSeconds, for at most $AsrStartConfirmSeconds; if it
    does not, the function raises Asr.JobUnconfirmed and adopts nothing.

    Reads:   Get-AsrReplicatedItem, ConvertTo-AsrItemSummary, Get-AsrRecoveryPoint, Select-AsrRecoveryPoint, Get-AsrJob, Wait-AsrJob,
             Test-AsrPendingJob, Get-AsrRpoMeasurement (no call), Get-AsrLease.
    Writes:  Start-AsrTestFailover and Start-AsrTestMigrate (a test failover or a test migration), Start-AsrTestFailoverCleanup and
             Start-AsrTestMigrateCleanup (the Site Recovery cleanup actions: only the cleanup handlers of the providers call them, and nothing in this
             module does), Set-AsrRunTags (a tags merge) and Write-AsrLease (a file under the artifacts folder of the run). There is no function that
             fails over, commits, reprotects, enables or disables anything, and no function name carries one of those verbs.
    Seams:   Get-AsrNow and Start-AsrSleep are the only places that read the clock or sleep; a test mocks them together as one fake clock.
    Budget:  $AsrCleanupWaitSeconds (420) and $AsrCleanupMarginSeconds (120) are Forge defaults and not Microsoft figures; Get-AsrCleanupBudgetSeconds
             is the one source of the -BudgetSeconds that the cleanup call sites of the group pass to Invoke-RestoreCleanup.

    Hybrid lists: Get-AsrVaultIdOfItem (the vault id of any object under a vault), Get-AsrReplicationAppliance, Get-AsrRecoveryServicesProvider,
             Get-AsrReplicationFabric, Get-AsrMigrationItem (the list of a vault, or one item by a migration-item id) and Get-AsrMigrationRecoveryPoint. They read only (GET), each
             path is built in one place from Read-AsrPagedList or Invoke-AsrRest, and each returns summaries that hold only the members that the Learn schemas of the lists document: a member that an answer lacks or holds in another type reads as an empty text, $null for an instant or a number and an empty list for a list.

    Typed errors. Every Asr.* error is a terminating ErrorRecord whose FullyQualifiedErrorId is the dotted name, wrapping one exception class,
    AsrError, with StatusCode, ServiceErrorCode, JobName, JobState, SecondsWaited and Items and a fixed message that names no identity:
    Asr.NotFound (404), Asr.Forbidden (401 and 403), Asr.Conflict (409), Asr.Refused (any other 4xx, or an answer in a shape the client refuses),
    Asr.NoResponse (a 5xx, no status, or ScanDeadlineExceeded), Asr.JobUnconfirmed, Asr.JobFailed, Asr.JobTimeout, Asr.NoRecoveryPoint,
    Asr.KindUnsupported, Asr.JobNeedsAttention (raised by Wait-AsrJob -RequireSuccess when the job ends the wait in a state other than Succeeded, Failed and Cancelled,     and by a caller that needs a success), Asr.CleanupNotFinished (raised by the
        cleanup handlers), Asr.ProvenanceUnproven and Asr.CleanupNotApplied (raised by both cleanup handlers, each with its own row in the table of messages) and Asr.LeftoverFound (raised by Assert-AsrNoLeftover of the leftover guard). A failure of the wrapper is mapped in one place.

    Lists come out of a function item by item, so a list of one item is the item and an empty list is nothing: wrap a call that must be a list in
    @(...). The module is ASCII and holds no GUID literal.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock, and the run tags come from the one writer.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ForgeRunTag.psm1')

# The one exception class of every Asr.* error. A dotted name cannot be a class name, so the id is carried by the ErrorRecord.
if (-not ('AsrError' -as [type])) {
    Add-Type -TypeDefinition @'
public class AsrError : System.Exception {
    public AsrError(string message) : base(message) { }
    public System.Nullable<int> StatusCode { get; set; }
    public string ServiceErrorCode { get; set; }
    public string JobName { get; set; }
    public string JobState { get; set; }
    public System.Nullable<int> SecondsWaited { get; set; }
    public string[] Items { get; set; }
}
'@
}

# ---- constants: one name per fixed value ----

$script:ArmHost = 'https://management.azure.com'
$script:AsrApiVersion = '2026-07-01'
$script:AsrTagsApiVersion = '2021-04-01'

# Forge defaults, not Microsoft figures. The cleanup bound and its margin are exported; the other two are named constants of this module.
# An exported variable is the same variable in every scope that imports the module, and ReadOnly would stop Remove-Module (and so the Remove-ModuleLoadedSince
# of the tests) from removing the module: a range of one value keeps another value out of it instead, from every scope.
foreach ($constant in @(@('AsrCleanupWaitSeconds', 420), @('AsrCleanupMarginSeconds', 120))) {
    New-Variable -Name $constant[0] -Value $constant[1] -Scope Script -WhatIf:$false -Confirm:$false
    (Get-Variable -Name $constant[0] -Scope Script).Attributes.Add([System.Management.Automation.ValidateRangeAttribute]::new([int]$constant[1], [int]$constant[1]))
}
# -WhatIf:$false: New-Variable follows the WhatIf preference of whoever imports the module, and a script that runs with -WhatIf and imports it must still get its constants.
New-Variable -Name AsrStartConfirmSeconds -Value 300 -Option ReadOnly -Scope Script -WhatIf:$false -Confirm:$false
New-Variable -Name AsrClockSkewSeconds -Value 120 -Option ReadOnly -Scope Script -WhatIf:$false -Confirm:$false
$script:AsrCleanupBudgetCapSeconds = 3600
$script:AsrConfirmPollSeconds = 5
$script:AsrMaxPages = 50

# The write of a lease file and its move into place can be refused for a moment (a scanner or an indexer of the machine holds the file or the destination: "Access to the path is denied", about once in
# 150 writes on the machines of the executors). Write-AsrLease runs the write of the temporary file and the move as one loop of AsrLeaseMoveAttempts tries and waits AsrLeaseMoveDelaySeconds times the
# number of the try that failed between two tries, through Start-AsrSleep; no provider keeps a retry of its own.
$script:AsrLeaseMoveAttempts = 3
$script:AsrLeaseMoveDelaySeconds = 0.2

# The scenario names of currentScenario (and of the current job of a migration item). Learn shows TestFailover(an item that waits to be cleaned up) and None for an
# item, TestFailoverCleanup only for a recovery plan and only None as the job name of a migration item, and lists no values: the three
# names after TestFailover are unverified: no live call has answered them.
$script:ScenarioTestFailover = 'TestFailover'
$script:ScenarioTestFailoverCleanup = 'TestFailoverCleanup'
$script:ScenarioTestMigrate = 'TestMigrate'
$script:ScenarioTestMigrateCleanup = 'TestMigrateCleanup'

# The word that the service writes where no job runs: the job id of an item after a cleanup ends /replicationJobs/None, and the scenarioName and the jobName are None in its samples.
# It is no job: nothing is pending through it and no caller can match it as a job name. It is compared as the exact word: the samples and the 154 examples of the stable
# specification spell it in no other letter case, so none and NONE stay job names, a documented choice that the tests pin.
$script:NoJobName = 'None'
# The operations that an item lists in allowedOperations when its cleanup is pending.
$script:OperationTestFailoverCleanup = 'TestFailoverCleanup'
$script:OperationTestMigrateCleanup = 'TestMigrateCleanup'

# The path words of the four write actions, each in one place.
$script:ActionTestFailover = 'testFailover'
$script:ActionTestFailoverCleanup = 'testFailoverCleanup'
$script:ActionTestMigrate = 'testMigrate'
$script:ActionTestMigrateCleanup = 'testMigrateCleanup'

# The states of a job: Learn lists NotStarted, InProgress, Succeeded, Failed, Cancelled, Suspended and Other, and a sample shows Cancelling, so the list is not closed.
# Wait-AsrJob polls the states of a job that is not over, returns on Succeeded, fails on Failed and Cancelled, and stops at once on every other state (Suspended, Other, a state that
# Learn does not list), returning the job whose State and StateDescription the caller reads: a test failover job waits in Suspended with WaitingForStopTestFailover.
$script:JobStatePolled = @('NotStarted', 'InProgress', 'Cancelling')
$script:JobStateFailed = @('Failed', 'Cancelled')
$script:JobStateSucceeded = 'Succeeded'

# The measurement of the replication RPO. A test compares the name and the unit with the row that Get-CanonicalMeasurementName returns.
$script:AsrRpoMeasurementName = 'replication.rpo'
$script:AsrRpoMeasurementUnit = 's'
$script:AsrMeasurementSource = 'platform'

# The provider-specific details type of an item and the kind it stands for. A classic type never maps to a modernized kind, and an unknown one is other.
$script:KindByInstanceType = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:KindByInstanceType['A2A'] = 'a2a'
$script:KindByInstanceType['InMageRcm'] = 'vmware-modernized'
$script:KindByInstanceType['HyperVReplicaAzure'] = 'hyperv'
$script:KindByInstanceType['InMageAzureV2'] = 'vmware-classic'

# The members of the provider-specific details that an item summary reads, per kind. unverified for every kind but a2a: the names of the hybrid kinds are
# not confirmed by a live read, and a kind with no entry reads as no RPO, no heartbeat and no recovery group, never as a guess.
$script:FieldByKind = @{
    a2a = @{ Rpo = 'rpoInSeconds'; RpoTime = 'lastRpoCalculatedTime'; Heartbeat = 'lastHeartbeat'; RecoveryGroup = 'recoveryAzureResourceGroupId'; RecoveryRegion = 'recoveryFabricLocation'; RecoveryNetwork = 'selectedRecoveryAzureNetworkId'; SourceMachine = 'fabricObjectId'; TestMachine = 'tfoAzureVMName' }
}

# The test-failover input of an item kind (only the Azure-to-Azure input is documented) and the test-migration input (the agentless
# call shape). A kind that is not listed is Asr.KindUnsupported.
$script:TestFailoverInstanceType = @{ a2a = 'A2A' }
$script:TestMigrateInstanceType = @{ 'vmware-cbt' = 'VMwareCbt' }

$script:AsrErrorMessage = @{
    'Asr.NotFound'            = 'The Site Recovery object was not found.'
    'Asr.Forbidden'           = 'The Site Recovery call was refused for lack of permission.'
    'Asr.Conflict'            = 'The Site Recovery call conflicts with the state of the object.'
    'Asr.Refused'             = 'The Site Recovery call was refused, or its answer has a shape that the client refuses.'
    'Asr.NoResponse'          = 'The Site Recovery call got no answer that settles whether it was accepted.'
    'Asr.JobUnconfirmed'      = 'The request was accepted but the item never showed the job that it started.'
    'Asr.JobFailed'           = 'The Site Recovery job did not succeed.'
    'Asr.JobTimeout'          = 'The Site Recovery job did not finish within the time allowed.'
    'Asr.NoRecoveryPoint'     = 'No recovery point fits the option.'
    'Asr.KindUnsupported'     = 'The kind of the item has no documented input for this operation.'
    'Asr.CleanupNotFinished'  = 'The cleanup did not finish within its bound; the item stays pending for the reconciler.'
    'Asr.JobNeedsAttention'   = 'The Site Recovery job stopped in a state that is neither a success nor a failure of its own, and needs a decision.'
    'Asr.LeftoverFound'       = 'Something of the run is left over: a test failover that still waits for its cleanup, or a resource of the run in its recovery group.'
    'Asr.ProvenanceUnproven'  = 'The pending test failover or test migration could not be proven to belong to this run, so it was not cleaned up.'
    'Asr.CleanupNotApplied'   = 'The service accepted the cleanup request and the test failover or test migration is still pending.'
}

# ---- reading answers ----

function Read-AsrField {
    <#
    .SYNOPSIS
        One member of a dictionary or of an object as {Found, Value}, found without regard to letter case (the service spells its members in camel case;
        a hand-written test body may not). The value sits inside the record, so the pipeline never unrolls a list.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $missing = [pscustomobject]@{ Found = $false; Value = $null }
    if ($null -eq $InputObject -or $InputObject -is [string]) { return $missing }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return [pscustomobject]@{ Found = $true; Value = $InputObject[$key] } }
        }
        return $missing
    }
    foreach ($property in $InputObject.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return [pscustomobject]@{ Found = $true; Value = $property.Value } }
    }
    $missing
}

function Read-AsrPath {
    # A value at a dotted path of members, as {Found, Value}.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Path)

    $current = [pscustomobject]@{ Found = $true; Value = $InputObject }
    foreach ($name in $Path.Split('.')) {
        $current = Read-AsrField -InputObject $current.Value -Name $name
        if (-not $current.Found) { return $current }
    }
    $current
}

function Get-AsrText {
    # A member that is a string, or an empty string; never a guess from another type.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Path)

    $found = Read-AsrPath -InputObject $InputObject -Path $Path
    if ($found.Found -and $found.Value -is [string]) { return $found.Value }
    ''
}

function ConvertTo-AsrUtc {
    <#
    .SYNOPSIS
        An instant as a UTC [datetime], or $null: a date of the kind Utc is kept, a local one is converted, one of unspecified kind is read only when
        -UnspecifiedAsUtc says so (a service time never is), and a text counts only when it ends in Z or an offset.
    #>
    [CmdletBinding()]
    [OutputType([System.Nullable[datetime]])]
    param([AllowNull()][object]$Value, [switch]$UnspecifiedAsUtc)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Utc) { return $Value }
        if ($Value.Kind -eq [System.DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        if ($UnspecifiedAsUtc) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
        return $null
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -isnot [string] -or -not [regex]::IsMatch($Value, '(?:Z|[+-][0-9]{2}:[0-9]{2})\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse($Value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed.UtcDateTime }
    $null
}

function ConvertTo-AsrNumber {
    # A finite number that is not negative, as a [double], or $null: a text that looks like a number is not one (the service sends numbers).
    [CmdletBinding()]
    [OutputType([System.Nullable[double]])]
    param([AllowNull()][object]$Value)

    $isNumber = $Value -is [byte] -or $Value -is [int16] -or $Value -is [int32] -or $Value -is [int64] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64] -or $Value -is [single] -or $Value -is [double] -or $Value -is [decimal]
    if (-not $isNumber) { return $null }
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number) -or $number -lt 0) { return $null }
    $number
}

function ConvertTo-AsrInteger {
    # A whole number that fits an int32, as an [int], or $null: a text that looks like a number is not one (the service sends numbers), and neither is a fraction or a value outside the range.
    [CmdletBinding()]
    [OutputType([System.Nullable[int]])]
    param([AllowNull()][object]$Value)

    $isNumber = $Value -is [byte] -or $Value -is [int16] -or $Value -is [int32] -or $Value -is [int64] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64] -or $Value -is [single] -or $Value -is [double] -or $Value -is [decimal]
    if (-not $isNumber) { return $null }
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number) -or $number -ne [math]::Floor($number) -or $number -lt [double][int]::MinValue -or $number -gt [double][int]::MaxValue) { return $null }
    [int]$number
}

# ---- the clock seam ----

function Get-AsrNow {
    <#
    .SYNOPSIS
        The current instant in UTC. With Start-AsrSleep, the only place of this module that reads the clock: a test mocks both as one fake clock.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow
}

function Start-AsrSleep {
    <#
    .SYNOPSIS
        Waits for a number of seconds (a fraction is allowed). The only place of this module that sleeps.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes no state: it only waits.')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][ValidateRange(0.001, 86400)][double]$Seconds)

    Start-Sleep -Milliseconds ([int][math]::Ceiling($Seconds * 1000))
}

# ---- typed errors ----

function New-AsrError {
    <#
    .SYNOPSIS
        The ErrorRecord of one Asr.* error: its FullyQualifiedErrorId is the dotted name, its exception is an AsrError with the facts, and its message is
        fixed text that names no identity. Throw it (throw (New-AsrError ...)); tests assert Should -Throw -ErrorId '<name>'.

    .PARAMETER ErrorId
        Asr. and a name of letters, for example Asr.CleanupNotFinished. A name that this module does not list gets a generic message.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][ValidatePattern('\AAsr\.[A-Z][A-Za-z]{2,40}\z', Options = 'None')][string]$ErrorId,
        [Nullable[int]]$StatusCode,
        [string]$ServiceErrorCode,
        [string]$JobName,
        [string]$JobState,
        [Nullable[int]]$SecondsWaited,
        [string[]]$Items
    )

    $message = $(if ($script:AsrErrorMessage.ContainsKey($ErrorId)) { $script:AsrErrorMessage[$ErrorId] } else { 'The Site Recovery operation failed.' })
    $exception = [AsrError]::new($message)
    if ($PSBoundParameters.ContainsKey('StatusCode')) { $exception.StatusCode = $StatusCode }
    if ($PSBoundParameters.ContainsKey('ServiceErrorCode')) { $exception.ServiceErrorCode = $ServiceErrorCode }
    if ($PSBoundParameters.ContainsKey('JobName')) { $exception.JobName = $JobName }
    if ($PSBoundParameters.ContainsKey('JobState')) { $exception.JobState = $JobState }
    if ($PSBoundParameters.ContainsKey('SecondsWaited')) { $exception.SecondsWaited = $SecondsWaited }
    if ($PSBoundParameters.ContainsKey('Items')) { $exception.Items = $Items }
    [System.Management.Automation.ErrorRecord]::new($exception, $ErrorId, [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
}

function Get-AsrErrorIdForStatus {
    # The one mapping of an HTTP status to an error id: 401 and 403 Asr.Forbidden, 404 Asr.NotFound, 409 Asr.Conflict, any other 4xx Asr.Refused, and
    # a 5xx or no status Asr.NoResponse (a gateway error can follow an accepted request, so it never settles anything).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$StatusCode)

    if ($null -eq $StatusCode) { return 'Asr.NoResponse' }
    $code = [int]$StatusCode
    if ($code -eq 401 -or $code -eq 403) { return 'Asr.Forbidden' }
    if ($code -eq 404) { return 'Asr.NotFound' }
    if ($code -eq 409) { return 'Asr.Conflict' }
    if ($code -ge 400 -and $code -lt 500) { return 'Asr.Refused' }
    'Asr.NoResponse'
}

function Invoke-AsrRest {
    <#
    .SYNOPSIS
        The one call of this module: Invoke-ScanAzRest with its failures mapped to the typed errors. ScanDeadlineExceeded and a failure with no status
        are Asr.NoResponse; ScanAzRestFailed is mapped by its StatusCode; any other error passes unchanged. A read is never turned into a what-if.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PATCH', IgnoreCase = $false)][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [object]$Body,
        [hashtable]$UriParameter
    )

    if ([string]::Equals($Method, 'GET', [System.StringComparison]::Ordinal)) { $WhatIfPreference = $false }
    $arguments = @{ Context = $Context; Method = $Method; Uri = $Uri }
    if ($PSBoundParameters.ContainsKey('Body')) { $arguments['Body'] = $Body }
    if ($PSBoundParameters.ContainsKey('UriParameter') -and $UriParameter.Count -gt 0) { $arguments['UriParameter'] = $UriParameter }
    try { Invoke-ScanAzRest @arguments }
    catch {
        $failure = $_
        $id = $failure.FullyQualifiedErrorId
        if ([string]::Equals($id, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw (New-AsrError -ErrorId 'Asr.NoResponse') }
        if (-not [string]::Equals($id, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { throw $failure }
        $status = $failure.Exception.StatusCode
        $service = [string]$failure.Exception.ServiceErrorCode
        $mapped = Get-AsrErrorIdForStatus -StatusCode $status
        if ($null -ne $status) { throw (New-AsrError -ErrorId $mapped -StatusCode ([int]$status) -ServiceErrorCode $service) }
        throw (New-AsrError -ErrorId $mapped -ServiceErrorCode $service)
    }
}

# ---- ids and paths: every id is checked before a path is built from it ----

function ConvertTo-AsrLiteralPattern {
    # A pattern for a literal that ignores the case of ASCII letters only, written with explicit classes: the IgnoreCase option would let the Kelvin
    # sign match a k.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Text)

    $builder = [System.Text.StringBuilder]::new()
    foreach ($character in $Text.ToCharArray()) {
        $code = [int]$character
        if (($code -ge 65 -and $code -le 90) -or ($code -ge 97 -and $code -le 122)) { $null = $builder.Append('[').Append([char]::ToLowerInvariant($character)).Append([char]::ToUpperInvariant($character)).Append(']') }
        else { $null = $builder.Append([regex]::Escape([string]$character)) }
    }
    $builder.ToString()
}

$script:Literal = { param([string]$Text) ConvertTo-AsrLiteralPattern -Text $Text }
$script:Guid = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
# A name segment: ASCII letters, digits, dot, underscore, semicolon and hyphen, and never a segment of dots only.
$script:Segment = '(?!\.{1,2}(?:/|\z))[A-Za-z0-9._;-]{1,260}'
$script:VaultPattern = '/' + (& $script:Literal 'subscriptions') + '/' + $script:Guid + '/' + (& $script:Literal 'resourceGroups') + '/(?!\.{1,2}/)[A-Za-z0-9._-]{1,90}/' + (& $script:Literal 'providers') + '/' + (& $script:Literal 'Microsoft.RecoveryServices') + '/' + (& $script:Literal 'vaults') + '/[A-Za-z0-9-]{2,50}'
$script:ContainerPattern = $script:VaultPattern + '/' + (& $script:Literal 'replicationFabrics') + '/' + $script:Segment + '/' + (& $script:Literal 'replicationProtectionContainers') + '/' + $script:Segment
$script:ItemPattern = $script:ContainerPattern + '/' + (& $script:Literal 'replicationProtectedItems') + '/' + $script:Segment
$script:MigrationItemPattern = $script:ContainerPattern + '/' + (& $script:Literal 'replicationMigrationItems') + '/' + $script:Segment
$script:JobPattern = $script:VaultPattern + '/' + (& $script:Literal 'replicationJobs') + '/[A-Za-z0-9][A-Za-z0-9._-]{0,99}'
$script:JobNamePattern = '\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z'
# The resources that a run tags: the machine that the platform created, its network interfaces and its disks, as the id of exactly one resource of one of three
# types (no child resource, no second provider, never a Site Recovery id); the subscription and the group are captured for the scope check of Set-AsrRunTags.
$script:TagTargetType = @('Microsoft.Compute/virtualMachines', 'Microsoft.Network/networkInterfaces', 'Microsoft.Compute/disks')
$script:TagTargetPattern = '/' + (& $script:Literal 'subscriptions') + '/(?<subscription>' + $script:Guid + ')/' + (& $script:Literal 'resourceGroups') + '/(?<group>(?!\.{1,2}/)[A-Za-z0-9._-]{1,90})/' + (& $script:Literal 'providers') + '/(?:' + (($script:TagTargetType | ForEach-Object { & $script:Literal $_ }) -join '|') + ')/' + $script:Segment
$script:RunIdPattern = '\A[a-z0-9][a-z0-9-]{0,39}\z'

function Test-AsrId {
    # Whether a text is exactly the id of one kind, matched whole, without regard to culture.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Pattern)

    $Value -is [string] -and [regex]::IsMatch($Value, '\A' + $Pattern + '\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Assert-AsrId {
    # Refuses an id of the wrong shape before any path is built from it. The message names the parameter and never the value.
    [CmdletBinding()]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Pattern, [Parameter(Mandatory)][string]$ParameterName)

    if (-not (Test-AsrId -Value $Value -Pattern $Pattern)) { throw [System.ArgumentException]::new("The value of $ParameterName is not the id of a Site Recovery object of the expected kind.", $ParameterName) }
}

function Get-AsrVaultIdOf {
    # The vault id that a fabric-level id belongs to.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id)

    $match = [regex]::Match($Id, '\A(?<vault>' + $script:VaultPattern + ')/', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $match.Groups['vault'].Value
}

function Get-AsrUri {
    # The one place where a request URL is put together: the ARM host, the path of an id and the api-version.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path, [string]$ApiVersion = $script:AsrApiVersion)

    '{0}{1}?api-version={2}' -f $script:ArmHost, $Path, $ApiVersion
}

function Get-AsrJobNameOf {
    # The name of a job from a job id (the final segment of a resource id) or from a bare name; empty when the text is neither.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string] -or $Text.Length -eq 0) { return '' }
    $name = $(if ($Text.Contains('/')) { $Text.Substring($Text.LastIndexOf('/') + 1) } else { $Text })
    if ([regex]::IsMatch($name, $script:JobNamePattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $name }
    ''
}

function Test-AsrNoJob {
    # Whether a name is the word that the service writes for no job (None, the exact word). Anything that is not a text is not it.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Name)

    $Name -is [string] -and [string]::Equals($Name, $script:NoJobName, [System.StringComparison]::Ordinal)
}

function Get-AsrCurrentJobNameOf {
    # The name of the job that an item is running, from the job id of its current scenario or current job: Get-AsrJobNameOf, except that the word None is no job and reads as empty.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Text)

    $name = Get-AsrJobNameOf -Text $Text
    if (Test-AsrNoJob -Name $name) { return '' }
    $name
}

function Get-AsrContextDeadline {
    # The deadline of a context as a UTC instant, or $null when it has none.
    [CmdletBinding()]
    [OutputType([System.Nullable[datetime]])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $found = Read-AsrField -InputObject $Context -Name 'DeadlineUtc'
    if (-not $found.Found -or $null -eq $found.Value) { return $null }
    ConvertTo-AsrUtc -Value $found.Value -UnspecifiedAsUtc
}

# ---- reading items ----

function Read-AsrPagedList {
    <#
    .SYNOPSIS
        Reads a list answer and follows nextLink to the end, in the order of the service. A next link must point at the same path on the ARM host with the
        same api-version; any other query parameter of it (the skip token) is passed as a parameter and never in the URL.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Path)

    $items = [System.Collections.Generic.List[object]]::new()
    $uri = Get-AsrUri -Path $Path
    $parameter = $null
    for ($page = 1; $page -le $script:AsrMaxPages; $page++) {
        $answer = $(if ($null -eq $parameter) { Invoke-AsrRest -Context $Context -Method GET -Uri $uri } else { Invoke-AsrRest -Context $Context -Method GET -Uri $uri -UriParameter $parameter })
        $value = Read-AsrField -InputObject $answer -Name 'value'
        if (-not $value.Found -or ($null -ne $value.Value -and ($value.Value -isnot [System.Collections.IList] -or $value.Value -is [string]))) { throw (New-AsrError -ErrorId 'Asr.Refused') }
        foreach ($item in @($value.Value)) { $items.Add($item) }
        $next = Read-AsrField -InputObject $answer -Name 'nextLink'
        if (-not $next.Found -or $null -eq $next.Value -or ($next.Value -is [string] -and $next.Value.Length -eq 0)) { return $items.ToArray() }
        if ($next.Value -isnot [string]) { throw (New-AsrError -ErrorId 'Asr.Refused') }
        $parameter = @{}
        $link = [regex]::Match($next.Value, '\A' + [regex]::Escape($script:ArmHost) + '(?<path>/[^?#]*)\?(?<query>[^#]*)\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        if (-not $link.Success -or -not [string]::Equals($link.Groups['path'].Value, $Path, [System.StringComparison]::OrdinalIgnoreCase)) { throw (New-AsrError -ErrorId 'Asr.Refused') }
        $versionSeen = $false
        foreach ($pair in $link.Groups['query'].Value.Split('&')) {
            $at = $pair.IndexOf('=')
            if ($at -le 0) { throw (New-AsrError -ErrorId 'Asr.Refused') }
            $name = [System.Uri]::UnescapeDataString($pair.Substring(0, $at))
            $text = [System.Uri]::UnescapeDataString($pair.Substring($at + 1))
            if ([string]::Equals($name, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) {
                if ($versionSeen -or -not [string]::Equals($text, $script:AsrApiVersion, [System.StringComparison]::Ordinal)) { throw (New-AsrError -ErrorId 'Asr.Refused') }
                $versionSeen = $true
                continue
            }
            if (-not [regex]::IsMatch($name, '\A[$A-Za-z][A-Za-z0-9._-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) -or $parameter.ContainsKey($name) -or $text.Length -eq 0 -or $text.Length -gt 4096 -or [regex]::IsMatch($text, '[\x00-\x1f\x7f]')) { throw (New-AsrError -ErrorId 'Asr.Refused') }
            $parameter[$name] = $text
        }
        if (-not $versionSeen) { throw (New-AsrError -ErrorId 'Asr.Refused') }
    }
    throw (New-AsrError -ErrorId 'Asr.Refused')
}

function Get-AsrReplicatedItem {
    <#
    .SYNOPSIS
        Lists the replicated items of a vault (following nextLink) or returns one item by its id.

    .DESCRIPTION
        Reads only. Without -ItemId it returns every item of the vault, one by one, as the service answered. With -ItemId (a replicated item id inside
        the vault) it returns that item, or raises Asr.NotFound for a 404. An item of another vault, or an id of another shape, is an ArgumentException
        before any call. An answer that is not a list (or an empty answer for one item) is Asr.Refused.

    .PARAMETER VaultId
        The id of the Recovery Services vault.

    .PARAMETER ItemId
        The id of one replicated item.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VaultId,
        [string]$ItemId
    )

    Assert-AsrId -Value $VaultId -Pattern $script:VaultPattern -ParameterName 'VaultId'
    if ($PSBoundParameters.ContainsKey('ItemId')) {
        Assert-AsrId -Value $ItemId -Pattern $script:ItemPattern -ParameterName 'ItemId'
        if (-not $ItemId.StartsWith($VaultId + '/', [System.StringComparison]::OrdinalIgnoreCase)) { throw [System.ArgumentException]::new('The item does not belong to the vault.', 'ItemId') }
        $item = Invoke-AsrRest -Context $Context -Method GET -Uri (Get-AsrUri -Path $ItemId)
        if ($null -eq $item) { throw (New-AsrError -ErrorId 'Asr.Refused') }
        return $item
    }
    foreach ($item in (Read-AsrPagedList -Context $Context -Path ($VaultId + '/replicationProtectedItems'))) { $item }
}

function Get-AsrCurrentJob {
    # The scenario, the job name and the start time of what an item is running: currentScenario for a protected item, and currentJob (its jobName is the
    # scenario) for a migration item. unverified for the migration item.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Properties)

    $scenario = Read-AsrField -InputObject $Properties -Name 'currentScenario'
    if ($scenario.Found -and $null -ne $scenario.Value) {
        return [pscustomobject]@{
            ScenarioName = (Get-AsrText -InputObject $scenario.Value -Path 'scenarioName')
            JobName      = (Get-AsrCurrentJobNameOf -Text (Get-AsrText -InputObject $scenario.Value -Path 'jobId'))
            StartUtc     = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $scenario.Value -Name 'startTime').Value)
        }
    }
    $job = Read-AsrField -InputObject $Properties -Name 'currentJob'
    if ($job.Found -and $null -ne $job.Value) {
        return [pscustomobject]@{
            ScenarioName = (Get-AsrText -InputObject $job.Value -Path 'jobName')
            JobName      = (Get-AsrCurrentJobNameOf -Text (Get-AsrText -InputObject $job.Value -Path 'jobId'))
            StartUtc     = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $job.Value -Name 'startTime').Value)
        }
    }
    [pscustomobject]@{ ScenarioName = ''; JobName = ''; StartUtc = $null }
}

function ConvertTo-AsrItemSummary {
    <#
    .SYNOPSIS
        The facts of one replicated item that the modules read, as {Id, Name, Kind, ReplicationHealth, ProtectionState, TestFailoverState,
        AllowedOperations, ActiveLocation, RpoSeconds, RpoCalculatedUtc, LastHeartbeatUtc, CurrentJobName, CurrentScenarioName,
        CurrentScenarioStartUtc, RecoveryNetworkId, RecoveryResourceGroupId, RecoveryRegion, TestMachineName, SourceResourceGroup}.

    .DESCRIPTION
        Kind comes from the type of the provider-specific details: A2A is a2a, InMageRcm vmware-modernized, HyperVReplicaAzure hyperv and InMageAzureV2
        vmware-classic; a classic type never maps to a modernized kind, and any other type (and an item with no details) is other. CurrentJobName is the
                final segment of currentScenario.jobId, which the service returns as a full job id; the word None, which it writes for no job, reads as no job (empty). The recovery group, region and network and the RPO come from
        the members that this module knows for the kind (a2a only: the names of the hybrid kinds are not confirmed by a live read and read as empty here); a
        member that the item does not carry reads as an empty text, $null for a number or an instant, and an empty list for AllowedOperations, never as
        a guess. Times are UTC; a time with no zone is not read. SourceResourceGroup is the group segment of the source machine id, empty when
        the details give none. The item may be an object or a dictionary.

    .PARAMETER Item
        One replicated item as Get-AsrReplicatedItem returns it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory, ValueFromPipeline)][AllowNull()][object]$Item)

    process {
        if ($null -eq $Item) { throw [System.ArgumentNullException]::new('Item') }
        $properties = (Read-AsrField -InputObject $Item -Name 'properties').Value
        $details = (Read-AsrField -InputObject $properties -Name 'providerSpecificDetails').Value
        $instanceType = Get-AsrText -InputObject $details -Path 'instanceType'
        $kind = 'other'
        $mapped = $null
        if ($instanceType.Length -gt 0 -and $script:KindByInstanceType.TryGetValue($instanceType, [ref]$mapped)) { $kind = $mapped }
        $field = $(if ($script:FieldByKind.ContainsKey($kind)) { $script:FieldByKind[$kind] } else { @{} })
        $read = { param([string]$Role) if ($field.ContainsKey($Role)) { (Read-AsrField -InputObject $details -Name $field[$Role]).Value } else { $null } }
        $textOf = { param([string]$Role) $value = & $read $Role; if ($value -is [string]) { $value } else { '' } }
        $operations = [System.Collections.Generic.List[string]]::new()
        $allowed = Read-AsrField -InputObject $properties -Name 'allowedOperations'
        if ($allowed.Found -and $allowed.Value -is [System.Collections.IList] -and $allowed.Value -isnot [string]) {
            foreach ($operation in $allowed.Value) { if ($operation -is [string] -and $operation.Length -gt 0) { $operations.Add($operation) } }
        }
        $current = Get-AsrCurrentJob -Properties $properties
        $sourceMachine = & $textOf 'SourceMachine'
        $sourceGroup = [regex]::Match($sourceMachine, '\A/' + (& $script:Literal 'subscriptions') + '/' + $script:Guid + '/' + (& $script:Literal 'resourceGroups') + '/(?<group>(?!\.{1,2}/)[A-Za-z0-9._-]{1,90})/', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        [pscustomobject][ordered]@{
            Id                      = (Get-AsrText -InputObject $Item -Path 'id')
            Name                    = (Get-AsrText -InputObject $Item -Path 'name')
            Kind                    = $kind
            ReplicationHealth       = (Get-AsrText -InputObject $properties -Path 'replicationHealth')
            ProtectionState         = (Get-AsrText -InputObject $properties -Path 'protectionState')
            TestFailoverState       = (Get-AsrText -InputObject $properties -Path 'testFailoverState')
            AllowedOperations       = [string[]]$operations.ToArray()
            ActiveLocation          = (Get-AsrText -InputObject $properties -Path 'activeLocation')
            RpoSeconds              = (ConvertTo-AsrNumber -Value (& $read 'Rpo'))
            RpoCalculatedUtc        = (ConvertTo-AsrUtc -Value (& $read 'RpoTime'))
            LastHeartbeatUtc        = (ConvertTo-AsrUtc -Value (& $read 'Heartbeat'))
            CurrentJobName          = $current.JobName
            CurrentScenarioName     = $current.ScenarioName
            CurrentScenarioStartUtc = $current.StartUtc
            RecoveryNetworkId       = (& $textOf 'RecoveryNetwork')
            RecoveryResourceGroupId = (& $textOf 'RecoveryGroup')
            RecoveryRegion          = (& $textOf 'RecoveryRegion')
            TestMachineName         = (& $textOf 'TestMachine')
            SourceResourceGroup     = $(if ($sourceGroup.Success) { $sourceGroup.Groups['group'].Value } else { '' })
        }
    }
}

# ---- recovery points ----

function Get-AsrRecoveryPoint {
    <#
    .SYNOPSIS
        The recovery points of one replicated item, in the order in which the service lists them (latest first), as {Id, Name, TimeUtc, Type}.

    .DESCRIPTION
        Id is the resource id of the point, which is what a test failover takes as its recovery point (unverified: no live call has answered it), Name its
        final segment, TimeUtc its recoveryPointTime and Type its recoveryPointType (ApplicationConsistent or CrashConsistent). Reads only; follows
        nextLink. An answer that is not a list is Asr.Refused.

    .PARAMETER ItemId
        The id of the replicated item.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$ItemId)

    Assert-AsrId -Value $ItemId -Pattern $script:ItemPattern -ParameterName 'ItemId'
    foreach ($point in (Read-AsrPagedList -Context $Context -Path ($ItemId + '/recoveryPoints'))) {
        $properties = (Read-AsrField -InputObject $point -Name 'properties').Value
        $id = Get-AsrText -InputObject $point -Path 'id'
        [pscustomobject][ordered]@{
            Id      = $id
            Name    = $(if ($id.Contains('/')) { $id.Substring($id.LastIndexOf('/') + 1) } else { (Get-AsrText -InputObject $point -Path 'name') })
            TimeUtc = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $properties -Name 'recoveryPointTime').Value)
            Type    = (Get-AsrText -InputObject $properties -Path 'recoveryPointType')
        }
    }
}

function Select-AsrRecoveryPoint {
    <#
    .SYNOPSIS
        The recovery point that one of the four options of a test failover names, as {Option, Id, Name, TimeUtc, Type}.

    .DESCRIPTION
        latest-processed is the first point listed; latest is a null id (the service takes the latest point at the start; no point is needed and an empty
        list is fine); latest-app-consistent is the first point of type ApplicationConsistent; custom is the newest point at or before -At. A missing
        point is Asr.NoRecoveryPoint, for an empty list with every option but latest. Learn documents only latest: "In case of latest recovery point, null should be passed"; it does not say how the portal options latest-processed and latest-app-consistent map to the body of an A2A test failover, so those two mappings, and custom as a
        point of the list sent as a full id, are unverified: no live call has answered them.

    .PARAMETER RecoveryPoint
        The points as Get-AsrRecoveryPoint returns them.

    .PARAMETER Option
        latest-processed, latest, latest-app-consistent or custom.

    .PARAMETER At
        The instant that custom counts back from (required for custom); a UTC or a local time, never one of unspecified kind.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$RecoveryPoint,
        [Parameter(Mandatory)][ValidateSet('latest-processed', 'latest', 'latest-app-consistent', 'custom', IgnoreCase = $false)][string]$Option,
        [datetime]$At
    )

    $points = @($RecoveryPoint | Where-Object { $null -ne $_ })
    $none = { throw (New-AsrError -ErrorId 'Asr.NoRecoveryPoint') }
    $describe = {
        param($Point)
        [pscustomobject][ordered]@{ Option = $Option; Id = [string]$Point.Id; Name = [string]$Point.Name; TimeUtc = $Point.TimeUtc; Type = [string]$Point.Type }
    }
    # ValidateSet compares with the culture, so an option with an ignorable character can pass it: check again, ordinally.
    $listed = $false
    foreach ($word in @('latest-processed', 'latest', 'latest-app-consistent', 'custom')) { if ([string]::Equals($word, $Option, [System.StringComparison]::Ordinal)) { $listed = $true } }
    if (-not $listed) { throw [System.ArgumentException]::new('The option is not one of the four.', 'Option') }
    if ([string]::Equals($Option, 'latest', [System.StringComparison]::Ordinal)) { return [pscustomobject][ordered]@{ Option = $Option; Id = $null; Name = ''; TimeUtc = $null; Type = '' } }
    if ($points.Count -eq 0) { & $none }
    if ([string]::Equals($Option, 'latest-processed', [System.StringComparison]::Ordinal)) { return (& $describe $points[0]) }
    if ([string]::Equals($Option, 'latest-app-consistent', [System.StringComparison]::Ordinal)) {
        foreach ($point in $points) { if ([string]::Equals([string]$point.Type, 'ApplicationConsistent', [System.StringComparison]::OrdinalIgnoreCase)) { return (& $describe $point) } }
        & $none
    }
    if (-not $PSBoundParameters.ContainsKey('At')) { throw [System.ArgumentException]::new('The option custom needs -At.', 'At') }
    if ($At.Kind -eq [System.DateTimeKind]::Unspecified) { throw [System.ArgumentException]::new('At must be a UTC or a local date and time; one of unspecified kind could be read an hour off.', 'At') }
    $limit = $At.ToUniversalTime()
    $best = $null
    foreach ($point in $points) {
        $time = ConvertTo-AsrUtc -Value $point.TimeUtc
        if ($null -eq $time -or $time -gt $limit) { continue }
        if ($null -eq $best -or $time -gt $best.Time) { $best = [pscustomobject]@{ Time = $time; Point = $point } }
    }
    if ($null -eq $best) { & $none }
    & $describe $best.Point
}

# ---- jobs ----

function Test-AsrJobState {
    # Whether a job state is one of a set of words, without regard to letter case; a state that carries an invisible character is another state, never one of the words.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$State, [Parameter(Mandatory)][string[]]$Set)

    foreach ($word in $Set) { if ([string]::Equals($State, $word, [System.StringComparison]::OrdinalIgnoreCase)) { return $true } }
    $false
}

function Get-AsrJob {
    <#
    .SYNOPSIS
        One replication job as {Id, State, StateDescription, StartUtc, EndUtc, Errors, ScenarioName, TestVmName, RecoveryPointId, RecoveryPointTimeUtc}.

    .DESCRIPTION
        Reads only. -JobId is the job name that the Start-* functions return, or the full job id; a bare name needs -VaultId, because a job is a child of
        a vault (an optional parameter). Errors holds, for each entry of errors[], the
        service error code (serviceErrorDetails.code, a string), the level and the provider error code (providerErrorDetails.errorCode, an integer) and never a message: the
        two codes are kept apart, a code of the other type is not read, and neither is turned into the other. TestVmName, RecoveryPointId and RecoveryPointTimeUtc come from the
        first entry of customDetails.protectedItemDetails[] (the members testVmName, recoveryPointId and recoveryPointTime of a test failover job; the only sample has no
        recovery point).

    .PARAMETER JobId
        The name of the job, or its full id.

    .PARAMETER VaultId
        The id of the vault, when -JobId is a bare name.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$JobId,
        [string]$VaultId
    )

    if (Test-AsrId -Value $JobId -Pattern $script:JobPattern) {
        $fromId = Get-AsrVaultIdOf -Id $JobId
        if ($PSBoundParameters.ContainsKey('VaultId') -and -not [string]::Equals($VaultId, $fromId, [System.StringComparison]::OrdinalIgnoreCase)) { throw [System.ArgumentException]::new('The job is not a job of the vault.', 'VaultId') }
        $vault = $fromId
        $name = $JobId.Substring($JobId.LastIndexOf('/') + 1)
    }
    else {
        if (-not [regex]::IsMatch($JobId, $script:JobNamePattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { throw [System.ArgumentException]::new('The value of JobId is neither a job name nor a job id.', 'JobId') }
        if (-not $PSBoundParameters.ContainsKey('VaultId')) { throw [System.ArgumentException]::new('A job name needs -VaultId: a job is a child of a vault.', 'VaultId') }
        Assert-AsrId -Value $VaultId -Pattern $script:VaultPattern -ParameterName 'VaultId'
        $vault = $VaultId
        $name = $JobId
    }
    $answer = Invoke-AsrRest -Context $Context -Method GET -Uri (Get-AsrUri -Path ($vault + '/replicationJobs/' + $name))
    if ($null -eq $answer) { throw (New-AsrError -ErrorId 'Asr.Refused') }
    $properties = (Read-AsrField -InputObject $answer -Name 'properties').Value
    $errors = [System.Collections.Generic.List[object]]::new()
    $listed = Read-AsrField -InputObject $properties -Name 'errors'
    if ($listed.Found -and $listed.Value -is [System.Collections.IList] -and $listed.Value -isnot [string]) {
        foreach ($entry in $listed.Value) {
            $errors.Add([pscustomobject][ordered]@{
                    Code              = (Get-AsrText -InputObject $entry -Path 'serviceErrorDetails.code')
                    Level             = (Get-AsrText -InputObject $entry -Path 'errorLevel')
                    ProviderErrorCode = (ConvertTo-AsrInteger -Value (Read-AsrPath -InputObject $entry -Path 'providerErrorDetails.errorCode').Value)
                })
        }
    }
    $testVm = ''
    $pointId = ''
    $pointTime = $null
    $protected = Read-AsrPath -InputObject $properties -Path 'customDetails.protectedItemDetails'
    if ($protected.Found -and $protected.Value -is [System.Collections.IList] -and $protected.Value -isnot [string]) {
        foreach ($detail in $protected.Value) {
            $candidate = Get-AsrText -InputObject $detail -Path 'testVmName'
            if ($candidate.Length -gt 0) {
                $testVm = $candidate
                $pointId = Get-AsrText -InputObject $detail -Path 'recoveryPointId'
                $pointTime = ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $detail -Name 'recoveryPointTime').Value
                break
            }
        }
    }
    [pscustomobject][ordered]@{
        Id                   = $name
        State                = (Get-AsrText -InputObject $properties -Path 'state')
        StateDescription     = (Get-AsrText -InputObject $properties -Path 'stateDescription')
        StartUtc             = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $properties -Name 'startTime').Value)
        EndUtc               = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $properties -Name 'endTime').Value)
        Errors               = $errors.ToArray()
        ScenarioName         = (Get-AsrText -InputObject $properties -Path 'scenarioName')
        TestVmName           = $testVm
        RecoveryPointId      = $pointId
        RecoveryPointTimeUtc = $pointTime
    }
}

function Get-AsrShownJobState {
    # The state of a job as an error may name it: a word of up to 40 letters and digits that starts with a letter, otherwise the fallback (a state is service text and is never shown as it came).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$State, [AllowEmptyString()][string]$Fallback = '')

    if ([regex]::IsMatch($State, '\A[A-Za-z][A-Za-z0-9]{0,39}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $State }
    $Fallback
}

function Wait-AsrJob {
    <#
    .SYNOPSIS
        Polls a job until it ends, and returns the job when it succeeded or stopped in a state that the caller must judge (or raises Asr.JobNeedsAttention for that state, with -RequireSuccess).

    .DESCRIPTION
        The job is read at least once. While its state is NotStarted, InProgress or Cancelling the function sleeps (never longer than the time left) and reads it
        again. Succeeded returns the job; Failed and Cancelled are Asr.JobFailed (the state is recorded on the error). Every other state, Suspended and Other and a state that Learn does
        not list included, ends the wait at once, never polled and never read as success: the function returns the job, and its State and StateDescription tell the
        caller, who knows its scenario, what happened. A test failover job, for one, waits in Suspended with WaitingForStopTestFailover, so the default is to return it. A caller that
        needs a success passes -RequireSuccess: the function then raises Asr.JobNeedsAttention (New-AsrError, with the job name and the state that it saw) instead of returning a job that is not
        Succeeded. The wait ends at -TimeoutMinutes after its start or at -DeadlineUtc, whichever comes
        first, with Asr.JobTimeout, on the injected clock (Get-AsrNow and Start-AsrSleep): the last read is made at that moment and the sleep before it is cut to the time left, so the
        wait ends at the bound and not before it. A read that gets no answer (Asr.NoResponse) is no news and the wait goes on until the bound; any other error of a read passes. The
        cleanup handlers share one deadline through -DeadlineUtc.

    .PARAMETER JobId
        The name of the job (the one that Start-* returned) or its full id.

    .PARAMETER TimeoutMinutes
        How long to wait at most, counted from the start of the wait.

    .PARAMETER PollSeconds
        The time between two reads.

    .PARAMETER DeadlineUtc
        An instant that also ends the wait.

    .PARAMETER VaultId
        The id of the vault, when -JobId is a bare name (see Get-AsrJob).

    .PARAMETER RequireSuccess
        Raises Asr.JobNeedsAttention when the wait ends in a state that is not Succeeded (and not Failed or Cancelled, which are Asr.JobFailed, nor a timeout, which is Asr.JobTimeout).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$JobId,
        [Parameter(Mandatory)][ValidateRange(0.001, 10080)][double]$TimeoutMinutes,
        [Parameter(Mandatory)][ValidateRange(0.001, 3600)][double]$PollSeconds,
        [datetime]$DeadlineUtc,
        [string]$VaultId,
        [switch]$RequireSuccess
    )

    $started = Get-AsrNow
    $bound = $started.AddMinutes($TimeoutMinutes)
    if ($PSBoundParameters.ContainsKey('DeadlineUtc')) {
        $deadline = ConvertTo-AsrUtc -Value $DeadlineUtc -UnspecifiedAsUtc
        if ($deadline -lt $bound) { $bound = $deadline }
    }
    $arguments = @{ Context = $Context; JobId = $JobId }
    if ($PSBoundParameters.ContainsKey('VaultId')) { $arguments['VaultId'] = $VaultId }
    $name = Get-AsrJobNameOf -Text $JobId
    $state = ''
    while ($true) {
        $job = $null
        try { $job = Get-AsrJob @arguments }
        catch { if (-not [string]::Equals($_.FullyQualifiedErrorId, 'Asr.NoResponse', [System.StringComparison]::Ordinal)) { throw } }
        if ($null -ne $job) {
            $state = $job.State
            if (Test-AsrJobState -State $state -Set @($script:JobStateSucceeded)) { return $job }
            if (Test-AsrJobState -State $state -Set $script:JobStateFailed) {
                throw (New-AsrError -ErrorId 'Asr.JobFailed' -JobName $name -JobState (Get-AsrShownJobState -State $state -Fallback '?'))
            }
            if (-not (Test-AsrJobState -State $state -Set $script:JobStatePolled)) {
                if ($RequireSuccess) { throw (New-AsrError -ErrorId 'Asr.JobNeedsAttention' -JobName $name -JobState (Get-AsrShownJobState -State $state -Fallback '?')) }
                return $job
            }
        }
        $now = Get-AsrNow
        $left = ($bound - $now).TotalSeconds
        if ($left -le 0) {
            throw (New-AsrError -ErrorId 'Asr.JobTimeout' -JobName $name -JobState (Get-AsrShownJobState -State $state) -SecondsWaited ([int][math]::Floor(($now - $started).TotalSeconds)))
        }
        Start-AsrSleep -Seconds ([math]::Min([double]$PollSeconds, [double]$left))
    }
}

# ---- starting a test failover or a test migration, and confirming the job from the item ----

function Confirm-AsrStartedJob {
    <#
    .SYNOPSIS
        Reads the item again until its current scenario names a job, is the expected scenario and started no earlier than the request less
        $AsrClockSkewSeconds, for at most $AsrStartConfirmSeconds (or until the deadline of the context when that is earlier), and returns the job name.
        Otherwise it raises Asr.JobUnconfirmed and adopts nothing. A read that gets no answer is no news. No header and no operation URL is read.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][string]$Scenario,
        [Parameter(Mandatory)][datetime]$RequestedAt
    )

    $started = Get-AsrNow
    $bound = $started.AddSeconds($script:AsrStartConfirmSeconds)
    $contextDeadline = Get-AsrContextDeadline -Context $Context
    if ($null -ne $contextDeadline -and $contextDeadline -lt $bound) { $bound = $contextDeadline }
    $earliest = $RequestedAt.AddSeconds(-$script:AsrClockSkewSeconds)
    while ($true) {
        $item = $null
        try { $item = Invoke-AsrRest -Context $Context -Method GET -Uri (Get-AsrUri -Path $ItemId) }
        catch { if (-not [string]::Equals($_.FullyQualifiedErrorId, 'Asr.NoResponse', [System.StringComparison]::Ordinal)) { throw } }
        if ($null -ne $item) {
            $current = Get-AsrCurrentJob -Properties (Read-AsrField -InputObject $item -Name 'properties').Value
            if ($current.JobName.Length -gt 0 -and [string]::Equals($current.ScenarioName, $Scenario, [System.StringComparison]::OrdinalIgnoreCase) -and $null -ne $current.StartUtc -and $current.StartUtc -ge $earliest) { return $current.JobName }
        }
        $now = Get-AsrNow
        $left = ($bound - $now).TotalSeconds
        if ($left -le 0) { throw (New-AsrError -ErrorId 'Asr.JobUnconfirmed' -SecondsWaited ([int][math]::Floor(($now - $started).TotalSeconds))) }
        Start-AsrSleep -Seconds ([math]::Min([double]$script:AsrConfirmPollSeconds, [double]$left))
    }
}

function Send-AsrStart {
    # POSTs one start action to an item and confirms the job from the item. The only place that sends one of the four write actions.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][string]$Scenario,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Body
    )

    $requestedAt = Get-AsrNow
    $null = Invoke-AsrRest -Context $Context -Method POST -Uri (Get-AsrUri -Path ($ItemId + '/' + $Action)) -Body $Body
    Confirm-AsrStartedJob -Context $Context -ItemId $ItemId -Scenario $Scenario -RequestedAt $requestedAt
}

function Assert-AsrRecoveryPointOfItem {
    # A recovery point id must be null (the latest point) or the id of a point of this item, with a name that is one path segment of the module's own token class (never a dot
    # segment, a slash, an escape, a space or a character outside the class); an empty text is a bug of the caller, never the latest point. The points of a protected
    # item are in its recoveryPoints, those of a migration item in its migrationRecoveryPoints.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$RecoveryPointId,
        [Parameter(Mandatory)][string]$ItemId,
        [ValidateSet('recoveryPoints', 'migrationRecoveryPoints', IgnoreCase = $false)][string]$Collection = 'recoveryPoints'
    )

    if ($null -eq $RecoveryPointId) { return }
    $prefix = $ItemId + '/' + $Collection + '/'
    if ($RecoveryPointId -isnot [string] -or $RecoveryPointId.Length -le $prefix.Length -or -not $RecoveryPointId.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -or $RecoveryPointId.Length -gt 1024 -or [regex]::IsMatch($RecoveryPointId, '[\x00-\x1f\x7f]') -or -not (Test-AsrId -Value $RecoveryPointId.Substring($prefix.Length) -Pattern $script:Segment)) {
        throw [System.ArgumentException]::new('The recovery point is neither null nor a point of this item.', 'RecoveryPointId')
    }
}

function Start-AsrTestFailover {
    <#
    .SYNOPSIS
        Starts a test failover of one replicated item into a network and returns the name of the job that it started, confirmed from the item.

    .DESCRIPTION
        POSTs the body that the Learn page defines: properties { failoverDirection PrimaryToRecovery, networkType VmNetworkAsInput, networkId, providerSpecificDetails
        { instanceType A2A, recoveryPointId } }. recoveryPointId belongs inside providerSpecificDetails and nowhere else; it is JSON null for the latest point ("null should be passed")
        and the full id of a recovery point of the item otherwise; cloudServiceCreationOption (optional) is not sent. unverified, because no live call has answered it: that A2A takes the full id
        of the point and not its name (the page says only "recovery point id"; the sister operations pass the full id), and the values failoverDirection and networkType (the page lists
        none: PrimaryToRecovery and VmNetworkAsInput come from the samples of other kinds). It refuses an empty network id (ArgumentException) and a kind with no documented input
        (Asr.KindUnsupported) before any call. An error response is the typed error of its status (Asr.Forbidden, Asr.Conflict, Asr.Refused), and a request with no answer that settles
        whether it was accepted (a transport failure, the deadline, a 5xx) is Asr.NoResponse: this module is the one place that tells the two apart, and it never adopts a pending job
        after either. The service answers 200 (the item) or 202; either way the job is confirmed from the item (see the module help): the job name is the final segment of
        currentScenario.jobId and is never taken from a header. Under -WhatIf nothing is sent and nothing is returned.

    .PARAMETER ItemId
        The id of the replicated item.

    .PARAMETER NetworkId
        The id of the isolated network that the test machine is attached to.

    .PARAMETER RecoveryPointId
        $null for the latest point, else the id of a recovery point of this item.

    .PARAMETER Kind
        The kind of the item as ConvertTo-AsrItemSummary reports it; only a2a has a documented input.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][string]$NetworkId,
        [Parameter(Mandatory)][AllowNull()][object]$RecoveryPointId,
        [Parameter(Mandatory)][string]$Kind
    )

    Assert-AsrId -Value $ItemId -Pattern $script:ItemPattern -ParameterName 'ItemId'
    if ([string]::IsNullOrWhiteSpace($NetworkId) -or [regex]::IsMatch($NetworkId, '[\x00-\x1f\x7f]')) { throw [System.ArgumentException]::new('A test failover needs the id of a network.', 'NetworkId') }
    Assert-AsrRecoveryPointOfItem -RecoveryPointId $RecoveryPointId -ItemId $ItemId
    $instanceType = $null
    if (-not $script:TestFailoverInstanceType.ContainsKey($Kind)) { throw (New-AsrError -ErrorId 'Asr.KindUnsupported') }
    $instanceType = $script:TestFailoverInstanceType[$Kind]
    $body = [ordered]@{ properties = [ordered]@{ failoverDirection = 'PrimaryToRecovery'; networkType = 'VmNetworkAsInput'; networkId = $NetworkId; providerSpecificDetails = [ordered]@{ instanceType = $instanceType; recoveryPointId = $RecoveryPointId } } }
    if (-not $PSCmdlet.ShouldProcess('one replicated item', 'Start a test failover')) { return }
    Send-AsrStart -Context $Context -ItemId $ItemId -Action $script:ActionTestFailover -Scenario $script:ScenarioTestFailover -Body $body
}

function Test-AsrItemCleanupPending {
    # Whether an item lists a cleanup operation as allowed, read from a fresh answer of the service.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$ItemId, [Parameter(Mandatory)][string]$Operation)

    $item = Invoke-AsrRest -Context $Context -Method GET -Uri (Get-AsrUri -Path $ItemId)
    if ($null -eq $item) { throw (New-AsrError -ErrorId 'Asr.Refused') }
    $allowed = Read-AsrPath -InputObject $item -Path 'properties.allowedOperations'
    if (-not $allowed.Found -or $allowed.Value -isnot [System.Collections.IList] -or $allowed.Value -is [string]) { return $false }
    # The loop variable has its own name: a variable name is not case sensitive, so $operation would be the parameter $Operation.
    foreach ($entry in $allowed.Value) { if ($entry -is [string] -and [string]::Equals($entry, $Operation, [System.StringComparison]::OrdinalIgnoreCase)) { return $true } }
    $false
}

function Start-AsrTestFailoverCleanup {
    <#
    .SYNOPSIS
        The Site Recovery cleanup action of a test failover: starts it and returns the name of the cleanup job, confirmed from the item.

    .DESCRIPTION
        Only the cleanup handler of the provider calls this function; nothing in this module does (removal belongs to Invoke-RestoreCleanup, and
        this is the action that its handler triggers). It reads the item first: when the item does not list TestFailoverCleanup as allowed there is
        nothing to clean and the function sends nothing and returns the text already-clean (what the service answers to a cleanup with no pending test
        failover is not documented). Otherwise it POSTs the body that the Learn page defines, properties.comments, a text of at most 1024
        characters, here 'forge drill <RunId>' (the answers are 200 and 202), and confirms the cleanup job from the item as Start-AsrTestFailover does (the
        scenario is the cleanup, and its start is not earlier than the request less the clock skew). unverified: that the item shows the cleanup as the scenario
        TestFailoverCleanup (Learn shows None for the item right after the request, and TestFailoverCleanup only for a recovery plan), which no live call has answered. A 409 while a job runs is Asr.Conflict for the handler to retry. Under -WhatIf nothing is sent.

    .PARAMETER ItemId
        The id of the replicated item.

    .PARAMETER RunId
        The run id of the context, lower case letters, digits and hyphens.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][string]$RunId
    )

    Assert-AsrId -Value $ItemId -Pattern $script:ItemPattern -ParameterName 'ItemId'
    if (-not [regex]::IsMatch($RunId, $script:RunIdPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { throw [System.ArgumentException]::new('The run id is not a run id.', 'RunId') }
    if (-not (Test-AsrItemCleanupPending -Context $Context -ItemId $ItemId -Operation $script:OperationTestFailoverCleanup)) { return 'already-clean' }
    if (-not $PSCmdlet.ShouldProcess('one replicated item', 'Start the cleanup of its test failover')) { return }
    Send-AsrStart -Context $Context -ItemId $ItemId -Action $script:ActionTestFailoverCleanup -Scenario $script:ScenarioTestFailoverCleanup -Body ([ordered]@{ properties = [ordered]@{ comments = ('forge drill ' + $RunId) } })
}

function Start-AsrTestMigrate {
    <#
    .SYNOPSIS
        Starts a test migration of one migration item and returns the job name, confirmed from the item (the optional Azure Migrate module).

    .DESCRIPTION
        POSTs testMigrate on a replicationMigrationItems item with the agentless input (kind vmware-cbt): properties.providerSpecificDetails with instanceType VMwareCbt, the recovery
        point id and the network id. The body is the one that the Learn page documents: recoveryPointId and networkId are its required members, the recovery point
        is the full id of a migrationRecoveryPoints resource of the item, the network the full id of a virtual network, and the optional vmNics, osUpgradeVersion and
        postMigrationSteps are not sent. The job is confirmed as Start-AsrTestFailover does; what is not documented is the name that the current job of a migration item shows while a
        test migration runs (Learn shows only None for it), so the scenario name TestMigrate is unverified: no live call has answered it. The agent-based
        path (VMware and physical servers) is not this call: Learn documents it as a test failover of a replicationProtectedItems item with an InMageRcm input,
        and every other kind is Asr.KindUnsupported. Under -WhatIf nothing is sent.

    .PARAMETER ItemId
        The id of the migration item.

    .PARAMETER RecoveryPointId
        The id of a migrationRecoveryPoints resource of this item; a test migration needs one, so null is refused.

    .PARAMETER Kind
        vmware-cbt.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][string]$NetworkId,
        [Parameter(Mandatory)][AllowNull()][object]$RecoveryPointId,
        [Parameter(Mandatory)][string]$Kind
    )

    Assert-AsrId -Value $ItemId -Pattern $script:MigrationItemPattern -ParameterName 'ItemId'
    if ([string]::IsNullOrWhiteSpace($NetworkId) -or [regex]::IsMatch($NetworkId, '[\x00-\x1f\x7f]')) { throw [System.ArgumentException]::new('A test migration needs the id of a network.', 'NetworkId') }
    if ($null -eq $RecoveryPointId) { throw [System.ArgumentException]::new('A test migration needs a recovery point.', 'RecoveryPointId') }
    Assert-AsrRecoveryPointOfItem -RecoveryPointId $RecoveryPointId -ItemId $ItemId -Collection 'migrationRecoveryPoints'
    if (-not $script:TestMigrateInstanceType.ContainsKey($Kind)) { throw (New-AsrError -ErrorId 'Asr.KindUnsupported') }
    $body = [ordered]@{ properties = [ordered]@{ providerSpecificDetails = [ordered]@{ instanceType = $script:TestMigrateInstanceType[$Kind]; recoveryPointId = $RecoveryPointId; networkId = $NetworkId } } }
    if (-not $PSCmdlet.ShouldProcess('one migration item', 'Start a test migration')) { return }
    Send-AsrStart -Context $Context -ItemId $ItemId -Action $script:ActionTestMigrate -Scenario $script:ScenarioTestMigrate -Body $body
}

function Start-AsrTestMigrateCleanup {
    <#
    .SYNOPSIS
        The cleanup action of a test migration: starts it and returns the name of the cleanup job, or already-clean when nothing is pending.

    .DESCRIPTION
        Only the cleanup handler of the migration module calls this function. It follows Start-AsrTestFailoverCleanup (the item must list TestMigrateCleanup as allowed, the comment is
        'forge drill <RunId>', the job is confirmed from the item). The body is the one that the Learn page documents: properties.comments, a string of at most 1024 characters, and the answers are 200 (the migration item) and 202. unverified: the name that the current job of the migration item shows during the cleanup, TestMigrateCleanup
        here (Learn names it nowhere), which no live call has answered.

    .PARAMETER ItemId
        The id of the migration item.

    .PARAMETER RunId
        The run id of the context.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][string]$RunId
    )

    Assert-AsrId -Value $ItemId -Pattern $script:MigrationItemPattern -ParameterName 'ItemId'
    if (-not [regex]::IsMatch($RunId, $script:RunIdPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { throw [System.ArgumentException]::new('The run id is not a run id.', 'RunId') }
    if (-not (Test-AsrItemCleanupPending -Context $Context -ItemId $ItemId -Operation $script:OperationTestMigrateCleanup)) { return 'already-clean' }
    if (-not $PSCmdlet.ShouldProcess('one migration item', 'Start the cleanup of its test migration')) { return }
    Send-AsrStart -Context $Context -ItemId $ItemId -Action $script:ActionTestMigrateCleanup -Scenario $script:ScenarioTestMigrateCleanup -Body ([ordered]@{ properties = [ordered]@{ comments = ('forge drill ' + $RunId) } })
}

# ---- the pending-job proof, the RPO and the cleanup budget ----

function Test-AsrPendingJob {
    <#
    .SYNOPSIS
        Whether an item waits for the cleanup of a test failover or test migration, and whether the job that is named on it is the one that is asked for:
        {Pending, JobMatches, CurrentJobName, State}. The provenance proof of both cleanup handlers.

    .DESCRIPTION
        Pending is true only when the item lists the cleanup operation as allowed (TestFailoverCleanup, or TestMigrateCleanup for -Kind migration) and
        names a current job. The word None, which the service writes where no job runs (the job id of an item after a cleanup ends /replicationJobs/None), is no job: an item that lists the
        cleanup and names None is not pending, its CurrentJobName is empty, and a -JobId of None never matches; only the exact word is no job, so none and NONE are job names.
        JobMatches is true only when Pending is true and the current job name (the final segment of currentScenario.jobId) equals
        -JobId without regard to letter case; an item with no pending cleanup, an item that names another job and an empty -JobId never match. State
        is the test failover (or test migration) state of the item. The function reads the item it is given (a summary from ConvertTo-AsrItemSummary, or
        the item as the service returned it), makes no call and never throws: anything that cannot be read is not pending.

    .PARAMETER Item
        The item summary, or the raw item.

    .PARAMETER JobId
        The job name that the cleanup ref carries.

    .PARAMETER Kind
        failover (the default) or migration.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Item,
        [AllowNull()][AllowEmptyString()][object]$JobId,
        [ValidateSet('failover', 'migration', IgnoreCase = $false)][string]$Kind = 'failover'
    )

    $negative = [pscustomobject][ordered]@{ Pending = $false; JobMatches = $false; CurrentJobName = ''; State = '' }
    try {
        $operation = $(if ([string]::Equals($Kind, 'migration', [System.StringComparison]::Ordinal)) { $script:OperationTestMigrateCleanup } else { $script:OperationTestFailoverCleanup })
        $summary = $Item
        $isSummary = $null -ne $Item -and $null -ne $Item.PSObject.Properties['CurrentJobName'] -and $null -ne $Item.PSObject.Properties['AllowedOperations']
        $allowed = @()
        $state = ''
        $name = ''
        if ($isSummary) {
            $allowed = @($summary.AllowedOperations)
            $name = [string]$summary.CurrentJobName
            $state = [string]$summary.TestFailoverState
        }
        elseif ($null -ne $Item) {
            $properties = (Read-AsrField -InputObject $Item -Name 'properties').Value
            $list = Read-AsrField -InputObject $properties -Name 'allowedOperations'
            if ($list.Found -and $list.Value -is [System.Collections.IList] -and $list.Value -isnot [string]) { $allowed = @($list.Value) }
            $name = (Get-AsrCurrentJob -Properties $properties).JobName
            $state = Get-AsrText -InputObject $properties -Path $(if ([string]::Equals($Kind, 'migration', [System.StringComparison]::Ordinal)) { 'testMigrateState' } else { 'testFailoverState' })
        }
        $listed = $false
        foreach ($entry in $allowed) { if ($entry -is [string] -and [string]::Equals($entry, $operation, [System.StringComparison]::OrdinalIgnoreCase)) { $listed = $true } }
        if (Test-AsrNoJob -Name $name) { $name = '' }
        $pending = $listed -and $name.Length -gt 0
        $same = $pending -and $JobId -is [string] -and $JobId.Length -gt 0 -and -not (Test-AsrNoJob -Name $JobId) -and [string]::Equals($name, $JobId, [System.StringComparison]::OrdinalIgnoreCase)
        [pscustomobject][ordered]@{ Pending = [bool]$pending; JobMatches = [bool]$same; CurrentJobName = $name; State = $state }
    }
    catch [System.Management.Automation.RuntimeException] { $negative }
}

function Get-AsrRpoMeasurement {
    <#
    .SYNOPSIS
        The stage-result measurement replication.rpo for a set of item summaries: the largest RpoSeconds, as {name, value, unit, source, observedAt}.

    .DESCRIPTION
        An RPO is never guessed, averaged or filled in: when any item reports no RPO (or a number that is not a finite, non-negative one), or there is no
        item at all, the function returns nothing. The value is the largest RpoSeconds in seconds (unit s, source platform) and observedAt is the latest RPO
        calculation time of the items, as UTC text with seven digits and a Z; when no item carries one, it is the moment of the read. The name and the unit
        are two named constants of this module, and a test compares them with the row of the canonical registry.

    .PARAMETER Item
        The item summaries.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Item)

    $items = @($Item | Where-Object { $null -ne $_ })
    if ($items.Count -eq 0) { return }
    $largest = $null
    $latest = $null
    foreach ($entry in $items) {
        $found = Read-AsrField -InputObject $entry -Name 'RpoSeconds'
        $number = $(if ($found.Found) { ConvertTo-AsrNumber -Value $found.Value } else { $null })
        if ($null -eq $number) { return }
        if ($null -eq $largest -or $number -gt $largest) { $largest = $number }
        $time = ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $entry -Name 'RpoCalculatedUtc').Value
        if ($null -ne $time -and ($null -eq $latest -or $time -gt $latest)) { $latest = $time }
    }
    if ($null -eq $latest) { $latest = Get-AsrNow }
    [pscustomobject][ordered]@{
        name       = $script:AsrRpoMeasurementName
        value      = [double]$largest
        unit       = $script:AsrRpoMeasurementUnit
        source     = $script:AsrMeasurementSource
        observedAt = $latest.ToString('o', [cultureinfo]::InvariantCulture)
    }
}

function Get-AsrCleanupBudgetSeconds {
    <#
    .SYNOPSIS
        The -BudgetSeconds that a cleanup call of this group passes to Invoke-RestoreCleanup: refs x (wait bound + margin) + margin, at most 3600.

    .DESCRIPTION
        The executor shares one budget between the refs of a call, so each ref gets its full wait bound plus the margin and one more margin covers the
        executor's own work. The executor refuses a budget above 3600, so the result is the smaller of the formula and 3600: for 1 to 6 refs
        it is the formula, for 7 or more it is 3600, and the refs that the executor has not started when the budget ends are failed with cleanup-timeout
        and stay owned for the next reconcile. A count below 1 is refused.

    .PARAMETER RefCount
        The number of cleanup refs of the call.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is pinned by the shared contract of the replication-restore group: it names the unit of the number that it returns.')]
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$RefCount)

    $formula = [long]$RefCount * ([long]$script:AsrCleanupWaitSeconds + [long]$script:AsrCleanupMarginSeconds) + [long]$script:AsrCleanupMarginSeconds
    [int][math]::Min($formula, [long]$script:AsrCleanupBudgetCapSeconds)
}

# ---- the run tags of a platform-created resource ----

function Set-AsrRunTags {
    <#
    .SYNOPSIS
        Merges the run and expiry tags of a run onto a resource that the platform created (the test machine, its network interfaces and its disks).

    .DESCRIPTION
        The tag set is the one that Get-ForgeRunTag returns (no tag name or value is typed here): the run id, and an expiry that is the end of the
        hold, so the number of minutes is counted from the injected clock to -ExpiresUtc, rounded up, at least 1 (the stage-module framework rule for the writer of a
        resource that is held for a bounded time). It is merged through the tags API of the resource (operation Merge), which never replaces the tags that
        are there. A failure is the typed error of the call; the provider turns it into the medium finding tag-failed and never lets it fail the run.
        Under -WhatIf nothing is sent. Returns the tag set.

        The id must be that of one machine, one network interface or one disk (exactly one provider type, never a child resource, a Site Recovery id or any
        other type), in the subscription of the context and outside its source CELL group (the context must carry SubscriptionId and SourceCellRg: it fails
        closed), so that no replicated item, vault or source machine can be tagged, and no source machine is handed to a sweep of expired resources. The group of
        the twin is no part of the rule: the test machine lands in the recovery group of the run. A refusal is an ArgumentException before any call, under -WhatIf too.

    .PARAMETER ResourceId
        The id of the resource (a machine, a network interface or a disk).

    .PARAMETER RunId
        The run id (the case id in a live run), lower case letters, digits and hyphens, at most 40.

    .PARAMETER ExpiresUtc
        The end of the hold (UTC, or local; never unspecified).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is pinned by the shared contract of the replication-restore group: it sets the tag set of a resource.')]
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][datetime]$ExpiresUtc
    )

    $target = [regex]::Match($ResourceId, '\A' + $script:TagTargetPattern + '\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $target.Success) { throw [System.ArgumentException]::new('The resource is not a machine, a network interface or a disk.', 'ResourceId') }
    $contextSubscription = Get-AsrText -InputObject $Context -Path 'SubscriptionId'
    if (-not (Test-AsrId -Value $contextSubscription -Pattern $script:Guid)) { throw [System.ArgumentException]::new('The context has no SubscriptionId, so the resource cannot be placed in the subscription of the run.', 'Context') }
    $sourceGroup = Get-AsrText -InputObject $Context -Path 'SourceCellRg'
    if ([string]::IsNullOrWhiteSpace($sourceGroup)) { throw [System.ArgumentException]::new('The context has no SourceCellRg, so the resource cannot be kept out of the source CELL group.', 'Context') }
    if (-not [string]::Equals($target.Groups['subscription'].Value, $contextSubscription, [System.StringComparison]::OrdinalIgnoreCase)) { throw [System.ArgumentException]::new('The resource is not in the subscription of the run.', 'ResourceId') }
    if ([string]::Equals($target.Groups['group'].Value, $sourceGroup, [System.StringComparison]::OrdinalIgnoreCase)) { throw [System.ArgumentException]::new('The resource is in the source CELL group.', 'ResourceId') }
    if (-not [regex]::IsMatch($RunId, $script:RunIdPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { throw [System.ArgumentException]::new('The run id is not a run id.', 'RunId') }
    if ($ExpiresUtc.Kind -eq [System.DateTimeKind]::Unspecified) { throw [System.ArgumentException]::new('ExpiresUtc must be a UTC or a local date and time.', 'ExpiresUtc') }
    $now = Get-AsrNow
    $minutes = [int][math]::Max(1.0, [math]::Ceiling(($ExpiresUtc.ToUniversalTime() - $now).TotalMinutes))
    $tag = Get-ForgeRunTag -RunId $RunId -TtlMinutes $minutes -Now $now
    if (-not $PSCmdlet.ShouldProcess('one resource', 'Merge the run tags')) { return $tag }
    $null = Invoke-AsrRest -Context $Context -Method PATCH -Uri (Get-AsrUri -Path ($ResourceId + '/providers/Microsoft.Resources/tags/default') -ApiVersion $script:AsrTagsApiVersion) -Body ([ordered]@{ operation = 'Merge'; properties = [ordered]@{ tags = $tag } })
    $tag
}

# ---- the run lease: a file that records a start request, so that a second call of one run is idempotent and a leftover can be attributed ----

function Get-AsrLeaseFolder {
    # The artifacts folder of a context, or an ArgumentException when it has none.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $folder = (Read-AsrField -InputObject $Context -Name 'ArtifactsDir').Value
    if ($folder -isnot [string] -or [string]::IsNullOrWhiteSpace($folder)) { throw [System.ArgumentException]::new('The context has no ArtifactsDir, so no lease can be read or written.', 'Context') }
    $folder
}

function Get-AsrLeaseFileName {
    # asr-lease-<RunId>-<12 lower-case hex characters of the SHA-256 of the lower-cased item id>.json
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][string]$ItemId)

    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($ItemId.ToLowerInvariant()))
    'asr-lease-{0}-{1}.json' -f $RunId, ([System.Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant())
}

function Format-AsrLeaseTime {
    # UTC, whole seconds, yyyy-MM-ddTHH:mm:ssZ.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $utc = $Value.ToUniversalTime()
    ([datetime]::new($utc.Ticks - ($utc.Ticks % [System.TimeSpan]::TicksPerSecond), [System.DateTimeKind]::Utc)).ToString('yyyy-MM-dd\THH:mm:ss\Z', [cultureinfo]::InvariantCulture)
}

function Read-AsrLeaseFile {
    # One lease file as an object, or $null when it is not a sound lease of the name it carries (a malformed file is skipped, never an error).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)

    $document = $null
    try { $document = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($Path)) }
    catch { return $null }
    try {
        $root = $document.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
        $member = @{}
        foreach ($property in $root.EnumerateObject()) { if ($member.ContainsKey($property.Name)) { return $null }; $member[$property.Name] = $property.Value }
        foreach ($required in @('schemaVersion', 'runId', 'itemId', 'jobName', 'startRequestedUtc', 'expiresUtc')) { if (-not $member.ContainsKey($required)) { return $null } }
        if ($member.Count -ne 6) { return $null }
        $version = [long]0
        if ($member['schemaVersion'].ValueKind -ne [System.Text.Json.JsonValueKind]::Number -or -not $member['schemaVersion'].TryGetInt64([ref]$version) -or $version -ne 1) { return $null }
        foreach ($text in @('runId', 'itemId', 'startRequestedUtc', 'expiresUtc')) { if ($member[$text].ValueKind -ne [System.Text.Json.JsonValueKind]::String) { return $null } }
        $runId = $member['runId'].GetString()
        $itemId = $member['itemId'].GetString()
        if (-not [regex]::IsMatch($runId, $script:RunIdPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) -or -not (Test-AsrId -Value $itemId -Pattern $script:ItemPattern)) { return $null }
        $jobName = $null
        if ($member['jobName'].ValueKind -eq [System.Text.Json.JsonValueKind]::String) {
            $jobName = $member['jobName'].GetString()
            if (-not [regex]::IsMatch($jobName, $script:JobNamePattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
        }
        elseif ($member['jobName'].ValueKind -ne [System.Text.Json.JsonValueKind]::Null) { return $null }
        $times = @{}
        foreach ($name in @('startRequestedUtc', 'expiresUtc')) {
            $parsed = [datetime]::MinValue
            $text = $member[$name].GetString()
            if (-not [regex]::IsMatch($text, '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) -or
                -not [datetime]::TryParseExact($text, 'yyyy-MM-dd\THH:mm:ss\Z', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$parsed)) { return $null }
            $times[$name] = $parsed
        }
        if (-not [string]::Equals([System.IO.Path]::GetFileName($Path), (Get-AsrLeaseFileName -RunId $runId -ItemId $itemId), [System.StringComparison]::Ordinal)) { return $null }
        [pscustomobject][ordered]@{ SchemaVersion = 1; RunId = $runId; ItemId = $itemId; JobName = $jobName; StartRequestedUtc = $times['startRequestedUtc']; ExpiresUtc = $times['expiresUtc'] }
    }
    finally { $document.Dispose() }
}

function Get-AsrLease {
    <#
    .SYNOPSIS
        The leases under the artifacts folder of a context, in the order of their file names, as {SchemaVersion, RunId, ItemId, JobName, StartRequestedUtc,
        ExpiresUtc}.

    .DESCRIPTION
        Reads the top-level asr-lease-*.json files of Context.ArtifactsDir and nothing below it. A file that is malformed (not JSON, not exactly the six
        members, a value of the wrong shape, or a run id and item that do not give its file name) is skipped. -RunId (ordinal) and -ItemId (without regard
        to letter case) narrow the result. A folder that does not exist holds no lease.

    .PARAMETER RunId
        Only the leases of this run.

    .PARAMETER ItemId
        Only the leases of this item.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [string]$RunId, [string]$ItemId)

    $folder = Get-AsrLeaseFolder -Context $Context
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { return }
    [string[]]$names = @(Get-ChildItem -LiteralPath $folder -File -Filter 'asr-lease-*.json' | ForEach-Object { $_.Name })
    [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
    foreach ($fileName in $names) {
        $lease = Read-AsrLeaseFile -Path (Join-Path $folder $fileName)
        if ($null -eq $lease) { continue }
        if ($PSBoundParameters.ContainsKey('RunId') -and -not [string]::Equals($lease.RunId, $RunId, [System.StringComparison]::Ordinal)) { continue }
        if ($PSBoundParameters.ContainsKey('ItemId') -and -not [string]::Equals($lease.ItemId, $ItemId, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $lease
    }
}

function Move-AsrLeaseFile {
    # The one move of a lease file into place, replacing the lease that is there: a seam, so that a test can refuse it as a scanner of the machine does for a moment.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination)

    [System.IO.File]::Move($Source, $Destination, $true)
}

function Write-AsrLeaseFile {
    # The one write of the temporary lease file: a seam of the same kind, so that a test can refuse the write too.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Text)

    [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

function Write-AsrLease {
    <#
    .SYNOPSIS
        Writes the lease of one start request: the run id, the item, the job name once it is known, and when the request was made and when the hold ends.

    .DESCRIPTION
        The file is <Context.ArtifactsDir>/asr-lease-<RunId>-<12 lower-case hex characters of the SHA-256 of the lower-cased item id>.json and holds
        {schemaVersion: 1, runId, itemId, jobName (a string or null), startRequestedUtc, expiresUtc} with UTC times written yyyy-MM-ddTHH:mm:ssZ. The
        provider writes it before the start call with no name and again with the confirmed name; a write never replaces a name with null. The file is
        written whole to a temporary file next to it and moved into place; a write or a move that is refused with an IOException or an UnauthorizedAccessException (a scanner of the machine holds the file
        or the destination for a moment) is tried again, as one loop of 3 tries in all around both, with a wait of 0.2 and then 0.4 seconds between the tries (Start-AsrSleep), and any other error and the
        third refusal go up as they are. Under -WhatIf nothing is written. Returns the lease as Get-AsrLease reads it.

    .PARAMETER ItemId
        The id of the replicated item.

    .PARAMETER StartRequestedUtc
        When the start request was made.

    .PARAMETER ExpiresUtc
        When the hold ends (the start request plus holdMinutes).

    .PARAMETER JobName
        The name of the job that the item confirmed.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][datetime]$StartRequestedUtc,
        [Parameter(Mandatory)][datetime]$ExpiresUtc,
        [string]$JobName
    )

    $runId = (Read-AsrField -InputObject $Context -Name 'RunId').Value
    if ($runId -isnot [string] -or -not [regex]::IsMatch($runId, $script:RunIdPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { throw [System.ArgumentException]::new('The context has no usable RunId.', 'Context') }
    $folder = Get-AsrLeaseFolder -Context $Context
    Assert-AsrId -Value $ItemId -Pattern $script:ItemPattern -ParameterName 'ItemId'
    foreach ($time in @($StartRequestedUtc, $ExpiresUtc)) { if ($time.Kind -eq [System.DateTimeKind]::Unspecified) { throw [System.ArgumentException]::new('A lease time must be a UTC or a local date and time.', 'StartRequestedUtc') } }
    if ($PSBoundParameters.ContainsKey('JobName') -and -not [regex]::IsMatch($JobName, $script:JobNamePattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { throw [System.ArgumentException]::new('The job name is not a job name.', 'JobName') }
    $path = Join-Path $folder (Get-AsrLeaseFileName -RunId $runId -ItemId $ItemId)
    $name = $(if ($PSBoundParameters.ContainsKey('JobName')) { $JobName } else { $null })
    if ($null -eq $name -and (Test-Path -LiteralPath $path -PathType Leaf)) {
        $existing = Read-AsrLeaseFile -Path $path
        if ($null -ne $existing) { $name = $existing.JobName }
    }
    $document = [ordered]@{ schemaVersion = 1; runId = $runId; itemId = $ItemId; jobName = $name; startRequestedUtc = (Format-AsrLeaseTime -Value $StartRequestedUtc); expiresUtc = (Format-AsrLeaseTime -Value $ExpiresUtc) }
    if ($PSCmdlet.ShouldProcess('the lease of one start request', 'Write')) {
        $null = New-Item -ItemType Directory -Path $folder -Force
        $temporary = $path + '.tmp'
        $text = (ConvertTo-Json -InputObject $document -Depth 3).Replace("`r`n", "`n") + "`n"
        for ($attempt = 1; $true; $attempt++) {
            try {
                Write-AsrLeaseFile -Path $temporary -Text $text
                Move-AsrLeaseFile -Source $temporary -Destination $path
                break
            }
            catch [System.IO.IOException], [System.UnauthorizedAccessException] {
                if ($attempt -ge $script:AsrLeaseMoveAttempts) { throw }
                Start-AsrSleep -Seconds ($script:AsrLeaseMoveDelaySeconds * $attempt)
            }
        }
    }
    [pscustomobject][ordered]@{ SchemaVersion = 1; RunId = $runId; ItemId = $ItemId; JobName = $name; StartRequestedUtc = $StartRequestedUtc.ToUniversalTime(); ExpiresUtc = $ExpiresUtc.ToUniversalTime() }
}

# ---- the hybrid lists: appliances, providers, fabrics, migration items and the recovery points of a migration item ----
# Every reader below sends GET only, builds its path in one place from Read-AsrPagedList or Invoke-AsrRest, and keeps only the members that the Learn schemas of the lists document. A member that an answer lacks, or holds in another type, reads as an empty text, $null for an instant, a number or a count, and an
# empty list for a list: nothing is a guess and no unexpected shape raises. The summaries have no Raw member, as the summaries above have none. The deadline of the context is the wrapper's:
# Invoke-ScanAzRest stops before it sends a request when Context.DeadlineUtc has passed, and Invoke-AsrRest maps that to Asr.NoResponse.

# The ids of anything under a vault: the vault and 1 to 12 segments below it (the deepest id that the module knows has 8).
$script:VaultChildPattern = $script:VaultPattern + '(?:/' + $script:Segment + '){1,12}'

# The type words that the quotes document: the one discriminator of the appliance details (Q-a2), and the two fabric details that hold components: VMwareDetails, the classic
# configuration server (Q-c3), and InMageRcmFabricSpecificDetails (Q-c4).
$script:ApplianceInstanceType = 'InMageRcm'
$script:FabricInstanceTypeClassic = 'VMware'
$script:FabricInstanceTypeModernized = 'InMageRcm'

# unverified: the kind that a fabric type word stands for. No page says that VMware is the classic fabric and InMageRcm the modernized one, or what VMwareV2 is (the dated quotes of the
# hybrid lists, "What no page says" 6; the six discriminators are Azure, HyperVSite, InMageRcm, VMware, VMwareV2 and VMM, and there is no AzStackHCI). The table follows the members that each
# type holds (string statuses and an expiry date for VMware, component statuses and no expiry date for InMageRcm). A word that is not in the table, VMwareV2 included, is other, and
# InstanceType of the summary keeps the word that the service sent.
$script:FabricKindByInstanceType = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:FabricKindByInstanceType['VMware'] = 'vmware-classic'
$script:FabricKindByInstanceType['InMageRcm'] = 'vmware-modernized'
$script:FabricKindByInstanceType['HyperVSite'] = 'hyperv'
$script:FabricKindByInstanceType['Azure'] = 'azure'
$script:FabricKindByInstanceType['VMM'] = 'vmm'

# The details type of a migration item that the quotes document (VMwareCbtMigrationDetails, Q-d2) and the kind that this module calls it, which is the one that Start-AsrTestMigrate takes.
# A type belongs in this table only with its documented members: the VMwareCbt members below are read for a type of this table and for no other.
$script:MigrationKindByInstanceType = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:MigrationKindByInstanceType['VMwareCbt'] = 'vmware-cbt'

function Get-AsrVaultIdOfItem {
    <#
    .SYNOPSIS
        The id of the vault that an id belongs to: the vault id that starts the id of a fabric, a container, a replicated item, a migration item, a job or a recovery point.

    .DESCRIPTION
        The public form of the check that the readers make: any id with the vault id as its prefix and 1 to 12 segments below it, and nothing else. The prefix comes back as it was written
        (the words subscriptions, resourceGroups, providers, Microsoft.RecoveryServices and vaults are read in any letter case). A bare vault id, an id with a trailing slash, a query string,
        a fragment or a line break, a dot segment, a segment outside the token class of the module or of more than 260 characters, and a vault of another provider are an ArgumentException that
        names the parameter and never the value. Makes no call.

    .PARAMETER ItemId
        The id of an object under a vault.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$ItemId)

    Assert-AsrId -Value $ItemId -Pattern $script:VaultChildPattern -ParameterName 'ItemId'
    Get-AsrVaultIdOf -Id $ItemId
}

function ConvertTo-AsrCount {
    # A count: a whole number from 0 to the largest int32, as an [int], or $null (a text that looks like a number, a fraction and a negative number are none).
    [CmdletBinding()]
    [OutputType([System.Nullable[int]])]
    param([AllowNull()][object]$Value)

    $number = ConvertTo-AsrInteger -Value $Value
    if ($null -ne $number -and $number -ge 0) { return $number }
    $null
}

function Get-AsrListEntry {
    # The entries of a list, one by one and as they are (a $null entry is kept, an entry that is a list stays one); nothing for a value that is not a list. Wrap a call in @(...).
    [CmdletBinding()]
    param([AllowNull()][object]$List)

    if ($List -isnot [System.Collections.IList]) { return }
    foreach ($entry in $List) { , $entry }
}

function Get-AsrTextList {
    # The non-empty texts of a list, in order; an entry of another type is left out, and a value that is not a list gives none. Wrap a call in @(...).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$List)

    foreach ($entry in @(Get-AsrListEntry -List $List)) { if ($entry -is [string] -and $entry.Length -gt 0) { $entry } }
}

function ConvertTo-AsrHealthError {
    # The entries of a list of HealthError (Q-b2) as {Code, Level}, one for each entry and in order. errorCode and errorLevel are texts; errorMessage is service text and is not read. An entry
    # that is not an object is an entry with empty members, so that the number of entries stays what the service sent. Wrap a call in @(...).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$List)

    foreach ($entry in @(Get-AsrListEntry -List $List)) {
        [pscustomobject][ordered]@{ Code = (Get-AsrText -InputObject $entry -Path 'errorCode'); Level = (Get-AsrText -InputObject $entry -Path 'errorLevel') }
    }
}

function ConvertTo-AsrRcmDra {
    # DraDetails (Q-a2, Q-c4): the health, the last heartbeat, the version and the health errors of a DRA. Every member is always there.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Details)

    [pscustomobject][ordered]@{
        Health           = (Get-AsrText -InputObject $Details -Path 'health')
        LastHeartbeatUtc = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $Details -Name 'lastHeartbeatUtc').Value)
        Version          = (Get-AsrText -InputObject $Details -Path 'version')
        Errors           = @(ConvertTo-AsrHealthError -List (Read-AsrField -InputObject $Details -Name 'healthErrors').Value)
    }
}

function ConvertTo-AsrRcmProcessServer {
    # ProcessServerDetails (Q-a2, Q-c4): the members of DraDetails, the five statuses (RcmComponentStatus: Healthy, Warning, Critical, Unknown) and the system load (an int64). Every member
    # is always there.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Details)

    [pscustomobject][ordered]@{
        Health               = (Get-AsrText -InputObject $Details -Path 'health')
        LastHeartbeatUtc     = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $Details -Name 'lastHeartbeatUtc').Value)
        Version              = (Get-AsrText -InputObject $Details -Path 'version')
        DiskUsageStatus      = (Get-AsrText -InputObject $Details -Path 'diskUsageStatus')
        MemoryUsageStatus    = (Get-AsrText -InputObject $Details -Path 'memoryUsageStatus')
        ProcessorUsageStatus = (Get-AsrText -InputObject $Details -Path 'processorUsageStatus')
        SystemLoad           = (ConvertTo-AsrNumber -Value (Read-AsrField -InputObject $Details -Name 'systemLoad').Value)
        SystemLoadStatus     = (Get-AsrText -InputObject $Details -Path 'systemLoadStatus')
        ThroughputStatus     = (Get-AsrText -InputObject $Details -Path 'throughputStatus')
        Errors               = @(ConvertTo-AsrHealthError -List (Read-AsrField -InputObject $Details -Name 'healthErrors').Value)
    }
}

function ConvertTo-AsrClassicProcessServer {
    # ProcessServer of VMwareDetails (Q-c3): the health, the health errors, the last heartbeat (lastHeartbeat) and the version status. Every member is always there.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Details)

    [pscustomobject][ordered]@{
        Health           = (Get-AsrText -InputObject $Details -Path 'health')
        Errors           = @(ConvertTo-AsrHealthError -List (Read-AsrField -InputObject $Details -Name 'healthErrors').Value)
        LastHeartbeatUtc = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $Details -Name 'lastHeartbeat').Value)
        VersionStatus    = (Get-AsrText -InputObject $Details -Path 'versionStatus')
    }
}

function ConvertTo-AsrClassicMasterTarget {
    # MasterTargetServer of VMwareDetails (Q-c3): the health errors and the last heartbeat (lastHeartbeat). Every member is always there.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Details)

    [pscustomobject][ordered]@{
        Errors           = @(ConvertTo-AsrHealthError -List (Read-AsrField -InputObject $Details -Name 'healthErrors').Value)
        LastHeartbeatUtc = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $Details -Name 'lastHeartbeat').Value)
    }
}

function Get-AsrReplicationAppliance {
    <#
    .SYNOPSIS
        The replication appliances of a vault, one summary for each appliance, as {Id, Name, InstanceType, Dra, ProcessServer}.

    .DESCRIPTION
        Reads only: one GET of <vault>/replicationAppliances, following nextLink to the end (a failure on a later page raises and yields nothing). Each item of the list has only properties (Q-a2),
        and its appliances sit at properties.providerSpecificDetails.appliances[] when the details type is InMageRcm, the one documented type, in any letter case; an item of another type, or of
        none, is skipped, because no page says where its appliances sit. Dra is {Health, LastHeartbeatUtc, Version, Errors} and ProcessServer is {Health, LastHeartbeatUtc, Version,
        DiskUsageStatus, MemoryUsageStatus, ProcessorUsageStatus, SystemLoad, SystemLoadStatus, ThroughputStatus, Errors}, Errors being the {Code, Level} of each health error and never its
        message. The words of the statuses pass through as the service sent them (ProtectionHealth: None, Normal, Warning, Critical; RcmComponentStatus: Healthy, Warning, Critical, Unknown); no
        page says which word is healthy. No page gives a populated sample of the list (the only sample holds no appliance), and no appliance has been observed. An answer that is not a list is
        Asr.Refused; a 403 is Asr.Forbidden, a 404 Asr.NotFound, and no answer or the deadline Asr.NoResponse.

    .PARAMETER VaultId
        The id of the Recovery Services vault.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$VaultId)

    Assert-AsrId -Value $VaultId -Pattern $script:VaultPattern -ParameterName 'VaultId'
    foreach ($entry in @(Read-AsrPagedList -Context $Context -Path ($VaultId + '/replicationAppliances'))) {
        $details = (Read-AsrPath -InputObject $entry -Path 'properties.providerSpecificDetails').Value
        $instanceType = Get-AsrText -InputObject $details -Path 'instanceType'
        if (-not [string]::Equals($instanceType, $script:ApplianceInstanceType, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        foreach ($appliance in @(Get-AsrListEntry -List (Read-AsrField -InputObject $details -Name 'appliances').Value)) {
            [pscustomobject][ordered]@{
                Id            = (Get-AsrText -InputObject $appliance -Path 'id')
                Name          = (Get-AsrText -InputObject $appliance -Path 'name')
                InstanceType  = $instanceType
                Dra           = (ConvertTo-AsrRcmDra -Details (Read-AsrField -InputObject $appliance -Name 'dra').Value)
                ProcessServer = (ConvertTo-AsrRcmProcessServer -Details (Read-AsrField -InputObject $appliance -Name 'processServer').Value)
            }
        }
    }
}

function ConvertTo-AsrProviderSummary {
    # One entry of the list of recovery services providers (Q-b2) as a summary. The id and the name of the envelope are not on a quoted page (unverified): the usual members of an Azure resource.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Entry)

    $properties = (Read-AsrField -InputObject $Entry -Name 'properties').Value
    $version = (Read-AsrField -InputObject $properties -Name 'providerVersionDetails').Value
    [pscustomobject][ordered]@{
        Id                       = (Get-AsrText -InputObject $Entry -Path 'id')
        Name                     = (Get-AsrText -InputObject $Entry -Path 'name')
        FriendlyName             = (Get-AsrText -InputObject $properties -Path 'friendlyName')
        MachineName              = (Get-AsrText -InputObject $properties -Path 'machineName')
        DraIdentifier            = (Get-AsrText -InputObject $properties -Path 'draIdentifier')
        FabricType               = (Get-AsrText -InputObject $properties -Path 'fabricType')
        ConnectionStatus         = (Get-AsrText -InputObject $properties -Path 'connectionStatus')
        LastHeartbeatUtc         = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $properties -Name 'lastHeartBeat').Value)
        ProviderVersion          = (Get-AsrText -InputObject $properties -Path 'providerVersion')
        ProviderVersionState     = (Get-AsrText -InputObject $properties -Path 'providerVersionState')
        ProviderVersionExpiryUtc = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $properties -Name 'providerVersionExpiryDate').Value)
        VersionDetails           = [pscustomobject][ordered]@{
            Status    = (Get-AsrText -InputObject $version -Path 'status')
            Version   = (Get-AsrText -InputObject $version -Path 'version')
            ExpiryUtc = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $version -Name 'expiryDate').Value)
        }
        ServerVersion            = (Get-AsrText -InputObject $properties -Path 'serverVersion')
        ProtectedItemCount       = (ConvertTo-AsrCount -Value (Read-AsrField -InputObject $properties -Name 'protectedItemCount').Value)
        AllowedScenarios         = [string[]]@(Get-AsrTextList -List (Read-AsrField -InputObject $properties -Name 'allowedScenarios').Value)
        HealthErrors             = @(ConvertTo-AsrHealthError -List (Read-AsrField -InputObject $properties -Name 'healthErrorDetails').Value)
    }
}

function Get-AsrRecoveryServicesProvider {
    <#
    .SYNOPSIS
        The recovery services providers of a vault, one summary for each entry of the list, as {Id, Name, FriendlyName, MachineName, DraIdentifier, FabricType, ConnectionStatus,
        LastHeartbeatUtc, ProviderVersion, ProviderVersionState, ProviderVersionExpiryUtc, VersionDetails, ServerVersion, ProtectedItemCount, AllowedScenarios, HealthErrors}.

    .DESCRIPTION
        Reads only: one GET of <vault>/replicationRecoveryServicesProviders, following nextLink to the end. LastHeartbeatUtc is lastHeartBeat (spelled so on the page), ProviderVersionExpiryUtc is
        providerVersionExpiryDate, VersionDetails is {Status, Version, ExpiryUtc} of providerVersionDetails (Status is AgentVersionStatus: Supported, NotSupported, Deprecated, UpdateRequired,
        SecurityUpdateRequired), ProtectedItemCount is a count (an integer of int32 range, never negative) and AllowedScenarios a list of texts. ConnectionStatus and ProviderVersionState are plain
        strings on the page, not enumerations, and no page lists their words beyond the samples Connected and Latest: they pass through as the service sent them. FabricType is the type of the
        site (the sample holds HyperVSite). The id and the name of the envelope are not on a quoted page (unverified). An entry that is not an object is a summary with empty members.

    .PARAMETER VaultId
        The id of the Recovery Services vault.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$VaultId)

    Assert-AsrId -Value $VaultId -Pattern $script:VaultPattern -ParameterName 'VaultId'
    foreach ($entry in @(Read-AsrPagedList -Context $Context -Path ($VaultId + '/replicationRecoveryServicesProviders'))) { ConvertTo-AsrProviderSummary -Entry $entry }
}

function ConvertTo-AsrFabricSummary {
    # One entry of the list of fabrics (Q-c1 to Q-c4) as a summary. The members of VMwareDetails (the classic configuration server) are read only for the type VMware, and those of
    # InMageRcmFabricSpecificDetails only for the type InMageRcm: each type holds its own members, and no quote gives the members of any other type.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Entry)

    $properties = (Read-AsrField -InputObject $Entry -Name 'properties').Value
    $custom = (Read-AsrField -InputObject $properties -Name 'customDetails').Value
    $instanceType = Get-AsrText -InputObject $custom -Path 'instanceType'
    $kind = 'other'
    $mapped = $null
    if ($instanceType.Length -gt 0 -and $script:FabricKindByInstanceType.TryGetValue($instanceType, [ref]$mapped)) { $kind = $mapped }
    $classic = $(if ([string]::Equals($instanceType, $script:FabricInstanceTypeClassic, [System.StringComparison]::OrdinalIgnoreCase)) { $custom } else { $null })
    $modernized = $(if ([string]::Equals($instanceType, $script:FabricInstanceTypeModernized, [System.StringComparison]::OrdinalIgnoreCase)) { $custom } else { $null })
    $proxies = (Read-AsrField -InputObject $modernized -Name 'rcmProxies').Value
    $classicServers = @(foreach ($server in @(Get-AsrListEntry -List (Read-AsrField -InputObject $classic -Name 'processServers').Value)) { ConvertTo-AsrClassicProcessServer -Details $server })
    $masterTargets = @(foreach ($target in @(Get-AsrListEntry -List (Read-AsrField -InputObject $classic -Name 'masterTargetServers').Value)) { ConvertTo-AsrClassicMasterTarget -Details $target })
    $dras = @(foreach ($dra in @(Get-AsrListEntry -List (Read-AsrField -InputObject $modernized -Name 'dras').Value)) { ConvertTo-AsrRcmDra -Details $dra })
    $rcmServers = @(foreach ($server in @(Get-AsrListEntry -List (Read-AsrField -InputObject $modernized -Name 'processServers').Value)) { ConvertTo-AsrRcmProcessServer -Details $server })
    [pscustomobject][ordered]@{
        Id                    = (Get-AsrText -InputObject $Entry -Path 'id')
        Name                  = (Get-AsrText -InputObject $Entry -Path 'name')
        InstanceType          = $instanceType
        Kind                  = $kind
        Health                = (Get-AsrText -InputObject $properties -Path 'health')
        HealthErrors          = @(ConvertTo-AsrHealthError -List (Read-AsrField -InputObject $properties -Name 'healthErrorDetails').Value)
        LastHeartbeatUtc      = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $classic -Name 'lastHeartbeat').Value)
        AgentExpiryUtc        = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $classic -Name 'agentExpiryDate').Value)
        VersionStatus         = (Get-AsrText -InputObject $classic -Path 'versionStatus')
        SystemLoadStatus      = (Get-AsrText -InputObject $classic -Path 'systemLoadStatus')
        ClassicProcessServers = $classicServers
        MasterTargetServers   = $masterTargets
        Dras                  = $dras
        RcmProcessServers     = $rcmServers
        RcmProxyCount         = $(if ($proxies -is [System.Collections.IList]) { $proxies.Count } else { $null })
    }
}

function Get-AsrReplicationFabric {
    <#
    .SYNOPSIS
        The replication fabrics of a vault, one summary for each entry of the list, as {Id, Name, InstanceType, Kind, Health, HealthErrors, LastHeartbeatUtc, AgentExpiryUtc, VersionStatus,
        SystemLoadStatus, ClassicProcessServers, MasterTargetServers, Dras, RcmProcessServers, RcmProxyCount}.

    .DESCRIPTION
        Reads only: one GET of <vault>/replicationFabrics, following nextLink to the end. The classic configuration server sits only here (VMwareDetails, the details of the type VMware), not on
        the providers: LastHeartbeatUtc (lastHeartbeat), AgentExpiryUtc (agentExpiryDate), VersionStatus and SystemLoadStatus (plain strings), ClassicProcessServers ({Health, Errors,
        LastHeartbeatUtc, VersionStatus}) and MasterTargetServers ({Errors, LastHeartbeatUtc}) are read only for that type. For the type InMageRcm the members are Dras ({Health, LastHeartbeatUtc,
        Version, Errors}), RcmProcessServers (as the ProcessServer of Get-AsrReplicationAppliance) and RcmProxyCount (the number of rcmProxies, whose members no quote gives; $null when the
        member is not a list); that type has no expiry member. The members of the other types (Azure, HyperVSite, VMwareV2, VMM) are not read. InstanceType is the type word that the service
        sent and Kind comes from a table that no page backs (unverified): VMware is vmware-classic, InMageRcm vmware-modernized, HyperVSite hyperv, Azure azure, VMM vmm, and any other word,
        VMwareV2 included, other. Health and the words of the statuses pass through as the service sent them. An entry that is not an object is a summary with empty members and the kind other.

    .PARAMETER VaultId
        The id of the Recovery Services vault.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$VaultId)

    Assert-AsrId -Value $VaultId -Pattern $script:VaultPattern -ParameterName 'VaultId'
    foreach ($entry in @(Read-AsrPagedList -Context $Context -Path ($VaultId + '/replicationFabrics'))) { ConvertTo-AsrFabricSummary -Entry $entry }
}

function ConvertTo-AsrMigrationItemSummary {
    # One migration item (Q-d1, Q-d2) as a summary. The VMwareCbt members are read only for a details type of $script:MigrationKindByInstanceType. currentJob.jobName is read as the scenario, as
    # Get-AsrCurrentJob reads it (unverified for the migration item); currentJob.startTime is not on a quoted page and is not read. The id of the envelope is not on a quoted page either (unverified).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Entry)

    $properties = (Read-AsrField -InputObject $Entry -Name 'properties').Value
    $details = (Read-AsrField -InputObject $properties -Name 'providerSpecificDetails').Value
    $instanceType = Get-AsrText -InputObject $details -Path 'instanceType'
    $mapped = $null
    $known = $instanceType.Length -gt 0 -and $script:MigrationKindByInstanceType.TryGetValue($instanceType, [ref]$mapped)
    $cbt = $(if ($known) { $details } else { $null })
    [pscustomobject][ordered]@{
        Id                          = (Get-AsrText -InputObject $Entry -Path 'id')
        Name                        = (Get-AsrText -InputObject $Entry -Path 'name')
        Kind                        = $(if ($known) { $mapped } else { 'other' })
        ProviderInstanceType        = $instanceType
        MachineName                 = (Get-AsrText -InputObject $properties -Path 'machineName')
        MigrationState              = (Get-AsrText -InputObject $properties -Path 'migrationState')
        MigrationStateDescription   = (Get-AsrText -InputObject $properties -Path 'migrationStateDescription')
        TestMigrateState            = (Get-AsrText -InputObject $properties -Path 'testMigrateState')
        TestMigrateStateDescription = (Get-AsrText -InputObject $properties -Path 'testMigrateStateDescription')
        AllowedOperations           = [string[]]@(Get-AsrTextList -List (Read-AsrField -InputObject $properties -Name 'allowedOperations').Value)
        CurrentJobName              = (Get-AsrCurrentJobNameOf -Text (Get-AsrText -InputObject $properties -Path 'currentJob.jobId'))
        CurrentScenarioName         = (Get-AsrText -InputObject $properties -Path 'currentJob.jobName')
        VmwareMachineId             = (Get-AsrText -InputObject $cbt -Path 'vmwareMachineId')
        TargetVmName                = (Get-AsrText -InputObject $cbt -Path 'targetVmName')
        TestNetworkId               = (Get-AsrText -InputObject $cbt -Path 'testNetworkId')
        MigrationRecoveryPointId    = (Get-AsrText -InputObject $cbt -Path 'migrationRecoveryPointId')
    }
}

function Get-AsrMigrationItem {
    <#
    .SYNOPSIS
        The migration items of a vault, or one migration item by its id, as {Id, Name, Kind, ProviderInstanceType, MachineName, MigrationState, MigrationStateDescription, TestMigrateState,
        TestMigrateStateDescription, AllowedOperations, CurrentJobName, CurrentScenarioName, VmwareMachineId, TargetVmName, TestNetworkId, MigrationRecoveryPointId}.

    .DESCRIPTION
        Reads only. Without -ItemId: one GET of <vault>/replicationMigrationItems, following nextLink to the end, one summary for each entry. With -ItemId (a migration item id inside the vault, of the
        form <vault>/replicationFabrics/<fabric>/replicationProtectionContainers/<container>/replicationMigrationItems/<item>): one GET of that id, the one summary, Asr.NotFound for a 404 and
        Asr.Refused for an empty answer; an item of another vault, an id of another shape (a replicated item id included) and a vault whose name only starts like the name of the vault are an
        ArgumentException before any call. Kind is vmware-cbt for the details type VMwareCbt, the one documented type, in any letter case, and other for any other type or none; ProviderInstanceType
        is the type word that the service sent. VmwareMachineId, TargetVmName, TestNetworkId and MigrationRecoveryPointId (the VMwareCbt members) are read for that type only. MigrationState has 17
        words and TestMigrateState 7 on the page (Q-d3); they pass through as the service sent them, and so do the descriptions. CurrentJobName is the final segment of currentJob.jobId (empty for the word None, which is no job) and
        CurrentScenarioName is currentJob.jobName (the sample holds None; unverified as the scenario). No populated VMwareCbt sample is on any page and no migration item has been observed.

    .PARAMETER VaultId
        The id of the Recovery Services vault.

    .PARAMETER ItemId
        The id of one migration item.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VaultId,
        [string]$ItemId
    )

    Assert-AsrId -Value $VaultId -Pattern $script:VaultPattern -ParameterName 'VaultId'
    if ($PSBoundParameters.ContainsKey('ItemId')) {
        Assert-AsrId -Value $ItemId -Pattern $script:MigrationItemPattern -ParameterName 'ItemId'
        if (-not $ItemId.StartsWith($VaultId + '/', [System.StringComparison]::OrdinalIgnoreCase)) { throw [System.ArgumentException]::new('The item does not belong to the vault.', 'ItemId') }
        $answer = Invoke-AsrRest -Context $Context -Method GET -Uri (Get-AsrUri -Path $ItemId)
        if ($null -eq $answer) { throw (New-AsrError -ErrorId 'Asr.Refused') }
        return (ConvertTo-AsrMigrationItemSummary -Entry $answer)
    }
    foreach ($entry in @(Read-AsrPagedList -Context $Context -Path ($VaultId + '/replicationMigrationItems'))) { ConvertTo-AsrMigrationItemSummary -Entry $entry }
}

function ConvertTo-AsrMigrationPointSummary {
    # One migration recovery point (Q-d5) as {Id, Name, TimeUtc, Type}, as Get-AsrRecoveryPoint reads a recovery point of a replicated item.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Entry)

    $properties = (Read-AsrField -InputObject $Entry -Name 'properties').Value
    $id = Get-AsrText -InputObject $Entry -Path 'id'
    [pscustomobject][ordered]@{
        Id      = $id
        Name    = $(if ($id.Contains('/')) { $id.Substring($id.LastIndexOf('/') + 1) } else { (Get-AsrText -InputObject $Entry -Path 'name') })
        TimeUtc = (ConvertTo-AsrUtc -Value (Read-AsrField -InputObject $properties -Name 'recoveryPointTime').Value)
        Type    = (Get-AsrText -InputObject $properties -Path 'recoveryPointType')
    }
}

function Get-AsrMigrationRecoveryPoint {
    <#
    .SYNOPSIS
        The recovery points of one migration item, in the order in which the service lists them, as {Id, Name, TimeUtc, Type}.

    .DESCRIPTION
        Reads only: one GET of <migration item id>/migrationRecoveryPoints, following nextLink to the end. Id is the id of the point, which is the id of the item and /migrationRecoveryPoints/ and
        the name of the point, Name its final segment (the name member when the id holds no slash), TimeUtc its recoveryPointTime and Type its recoveryPointType (MigrationRecoveryPointType:
        NotSpecified, ApplicationConsistent, CrashConsistent; the word passes through as the service sent it). An id that is not a migration item id (a replicated item id, a recovery point id,
        a trailing slash, a line feed, a dot segment) is an ArgumentException before any call.

    .PARAMETER ItemId
        The id of the migration item.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$ItemId)

    Assert-AsrId -Value $ItemId -Pattern $script:MigrationItemPattern -ParameterName 'ItemId'
    foreach ($entry in @(Read-AsrPagedList -Context $Context -Path ($ItemId + '/migrationRecoveryPoints'))) { ConvertTo-AsrMigrationPointSummary -Entry $entry }
}

Export-ModuleMember -Function Get-AsrVaultIdOfItem, Get-AsrReplicationAppliance, Get-AsrRecoveryServicesProvider, Get-AsrReplicationFabric, Get-AsrMigrationItem, Get-AsrMigrationRecoveryPoint

Export-ModuleMember -Function Get-AsrReplicatedItem, ConvertTo-AsrItemSummary, Get-AsrRecoveryPoint, Select-AsrRecoveryPoint, Get-AsrJob, Wait-AsrJob, Start-AsrTestFailover, Start-AsrTestFailoverCleanup, Start-AsrTestMigrate, Start-AsrTestMigrateCleanup, Test-AsrPendingJob, Get-AsrRpoMeasurement, Set-AsrRunTags, Get-AsrNow, Start-AsrSleep, Get-AsrCleanupBudgetSeconds, Write-AsrLease, Get-AsrLease, New-AsrError -Variable AsrCleanupWaitSeconds, AsrCleanupMarginSeconds
