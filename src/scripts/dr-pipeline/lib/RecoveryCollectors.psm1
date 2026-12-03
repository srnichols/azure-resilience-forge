#Requires -Version 7.4

<#
.SYNOPSIS
    The platform collectors of a drill: what Azure Backup and Azure Site Recovery report about a restore, as stage-result measurements that Get-MeasuredRecovery reads.

.DESCRIPTION
    Exports exactly nine functions:

        Get-VaultKind               the kind of a vault from the whole path segments of its id: recovery-services, backup-vault, other or none (pure)
        Get-ProviderTimingGap       which of the job clock, the recovery point time and the replication RPO the provider result lacks (pure)
        Get-ForgeTimerMeasurements  restore.requested and restore.data.ready, copied from Context.Restore.Timings as forge-timer measurements
        Get-BackupJobTiming         the restore job of a Recovery Services vault
        Get-DataProtectionJobTiming the restore job of a Backup vault (Data Protection)
        Get-SiteRecoveryJobTiming   the replication job of a Recovery Services vault and the replication RPO of its replicated item
        Get-RecoveryPointInfo       the creation time, the consistency word and the tier words of a recovery point of either vault kind
        Invoke-RtoCollector         the whole run of the module rto-collector: -Context, -Options and -Preflight, returns one stage-module result
        Invoke-RpoCollector         the whole run of the module rpo-collector, the same

    Platform first, timers second. A provider result already carries platform timings: when nothing is lacking a collector makes no call, adds no
    measurement and reports complete with the scope unit field. It reads the platform only for what the provider result lacks, GET only, through Invoke-ScanAzRest with its default
    method and never anything else: no -Method, no -Body, no az. A time that is missing or cannot be read is left out, never now and never a guess. A result carries no vault, job,
    backup-instance or protected-item name: the evidence file holds the first 12 characters of a SHA-256 instead. A filter is never trusted (no time filter was shown to be honoured):
    every candidate is selected again on the client. The module never reads the Activity Log and never sends a time-window filter.

    Every shape here is documented, derived or observed-shape (a shape that was seen once in a live answer): no job, recovery point or replicated item was available to read, so nothing was validated live.
    The constants block below is the one place that holds the api-versions, the bounds, the words and the tables; a test compares it with its sources.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: the orchestrator and the profile module load the same modules, and a second load would replace the ones they hold.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

function ConvertTo-OrdinalMap {
    # A dictionary of text to text that compares its keys ordinally, so that a word in another letter case, or with an invisible character in it, is another word.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    param([Parameter(Mandatory)][hashtable]$Pair)

    $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    foreach ($key in $Pair.Keys) { $map.Add([string]$key, [string]$Pair[$key]) }
    $map
}

# ---- constants block: the one place that holds the api-versions, the bounds, the words and the tables of this library ----

$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture

# The api-versions. The service answered 2026-10-01 for the Recovery Services jobs lists and 2026-07-01 for the vault lists and the replicated items; the Data
# Protection version is documented only, because no Backup vault was available to read. The recovery points read and the replication jobs read are unverified.
$script:BackupApiVersion = '2026-10-01'
$script:DataProtectionApiVersion = '2026-07-01'
$script:SiteRecoveryApiVersion = '2026-07-01'

# The bounds: pages of a list of jobs, pages of a list that the rpo-collector reads (recovery points, replicated items), the start skew of the job search, the ambiguity of two candidates (60 seconds
# or less apart is ambiguous), the tolerance of the duration check, the hash prefix.
$script:MaxJobPages = 5
$script:MaxRecoveryPointPages = 5
$script:StartSkewSeconds = 300
$script:AmbiguitySeconds = 60
$script:DurationToleranceSeconds = 1
$script:HashPrefixLength = 12

# The measurements that this library writes and the unit that the canonical registry gives each (a test compares the table with the registry), and who writes which name.
$script:RtoModuleId = 'rto-collector'
$script:RpoModuleId = 'rpo-collector'
$script:ClockName = @{
    Requested      = 'restore.requested'
    JobStarted     = 'restore.job.started'
    JobCompleted   = 'restore.job.completed'
    DataReady      = 'restore.data.ready'
    JobDuration    = 'restore.job.duration'
    PointCreated   = 'restore.recoverypoint.created'
    PointAge       = 'restore.recoverypoint.age'
    ReplicationRpo = 'replication.rpo'
}
$script:ClockUnit = [ordered]@{
    ($script:ClockName.Requested)      = 'utc'
    ($script:ClockName.JobStarted)     = 'utc'
    ($script:ClockName.JobCompleted)   = 'utc'
    ($script:ClockName.DataReady)      = 'utc'
    ($script:ClockName.JobDuration)    = 's'
    ($script:ClockName.PointCreated)   = 'utc'
    ($script:ClockName.PointAge)       = 's'
    ($script:ClockName.ReplicationRpo) = 's'
}
$script:ModuleMeasurement = @{
    ($script:RtoModuleId) = @($script:ClockName.JobStarted, $script:ClockName.JobCompleted, $script:ClockName.JobDuration, $script:ClockName.Requested, $script:ClockName.DataReady)
    ($script:RpoModuleId) = @($script:ClockName.PointCreated, $script:ClockName.PointAge, $script:ClockName.ReplicationRpo)
}

# The reasons that this group adds; the canonical ones (role, timeout, customer-config, engine-error) are used as the registry has them.
$script:ReasonFieldAbsent = 'platform-field-absent'
$script:ReasonJobNotFound = 'job-not-found'
$script:ReasonInputFormat = 'input-format'
$script:ReasonNoPlatformJob = 'no-platform-job'
$script:ReasonRole = 'role'
$script:ReasonTimeout = 'timeout'
$script:ReasonCustomerConfig = 'customer-config'
$script:ReasonEngineError = 'engine-error'
$script:AddedReason = @($script:ReasonFieldAbsent, $script:ReasonJobNotFound, $script:ReasonInputFormat, $script:ReasonNoPlatformJob)

# The path kinds (the three ways to reach a job) and the built-in role that each one needs, by its name, at the scope vault.
$script:PathBackup = 'backup'
$script:PathDataProtection = 'dataprotection'
$script:PathSiteRecovery = 'siterecovery'
$script:RoleName = @{ ($script:PathBackup) = 'Backup Reader'; ($script:PathDataProtection) = 'Reader'; ($script:PathSiteRecovery) = 'Site Recovery Reader' }

# The sources of a measurement, and the source of the age of the recovery point: a Forge timer when the start is the request instant, the platform when it is the start of the job.
$script:SourcePlatform = 'platform'
$script:SourceForgeTimer = 'forge-timer'
$script:AgeStartRequest = 'request-instant'
$script:AgeStartJob = 'job-start'
$script:AgeSourceTable = [ordered]@{ ($script:AgeStartRequest) = $script:SourceForgeTimer; ($script:AgeStartJob) = $script:SourcePlatform }

# The vault kinds, the ARM namespaces and types that decide them, the source word of a Site Recovery recovery point and the provider kinds that have no platform job.
$script:KindRecoveryServices = 'recovery-services'
$script:KindBackupVault = 'backup-vault'
$script:KindOther = 'other'
$script:KindNone = 'none'
$script:RecoveryServicesNamespace = 'Microsoft.RecoveryServices'
$script:RecoveryServicesType = 'vaults'
$script:DataProtectionNamespace = 'Microsoft.DataProtection'
$script:BackupVaultType = 'backupVaults'
$script:SiteRecoverySource = 'azure-site-recovery'
$script:NoPlatformProviderKind = @('oss', 'partner')

# The consistency words of Azure Backup, compared exactly: any other word is unknown, never application. A Data Protection recovery point documents no consistency level.
$script:ConsistencyWord = ConvertTo-OrdinalMap -Pair @{ AppConsistent = 'application'; FileSystemConsistent = 'file-system'; CrashConsistent = 'crash' }
$script:UnknownWord = 'unknown'

# The status words of a job, compared exactly: what a word means for a restore job. Any other word, a word in another letter case and a word that is not
# text are other: no completion time, partial(platform-field-absent), and the word is recorded as a token in the evidence and never as a name.
$script:StateFinished = 'finished'
$script:StateInProgress = 'in-progress'
$script:StateFailed = 'failed'
$script:StateCancelled = 'cancelled'
$script:StateTable = @{
    ($script:PathBackup)         = ConvertTo-OrdinalMap -Pair @{ Completed = $script:StateFinished; CompletedWithWarnings = $script:StateFinished; InProgress = $script:StateInProgress; Failed = $script:StateFailed; Cancelled = $script:StateCancelled }
    ($script:PathDataProtection) = ConvertTo-OrdinalMap -Pair @{ Completed = $script:StateFinished; CompletedWithWarnings = $script:StateFinished; InProgress = $script:StateInProgress; Failed = $script:StateFailed; Cancelled = $script:StateFailed }
    ($script:PathSiteRecovery)   = ConvertTo-OrdinalMap -Pair @{ Succeeded = $script:StateFinished; Failed = $script:StateFailed; InProgress = $script:StateInProgress }
}
$script:OtherState = 'other'

# The fields that count for the coverage of each module (the scope unit is field), named as Context.Restore.Timings names them where a timing is one, and the evidence file.
$script:TimingMember = @{ Requested = 'requestedAt'; JobStarted = 'jobStartedAt'; JobCompleted = 'jobCompletedAt'; DataReady = 'dataReadyAt' }
$script:PointTimeField = 'recoveryPointTime'
$script:FieldTable = @{
    ($script:RtoModuleId) = @($script:TimingMember.JobStarted, $script:TimingMember.JobCompleted)
    ($script:RpoModuleId) = @($script:PointTimeField)
}
$script:ReplicationField = 'replicationRpo'
$script:EvidenceSchemaVersion = '1'
$script:EvidenceFileSuffix = '.evidence.json'

# The patterns of a platform duration: the ISO 8601 form with at most seven fractional digits on the seconds, and the form [d.]hh:mm:ss[.fffffff]. Both are matched
# case-sensitively and anchored, and a sign, a month, a year, a week or a number never matches.
$script:IsoJobDurationPattern = '\AP(?=[0-9T])(?:[0-9]+D)?(?:T(?=[0-9])(?:[0-9]+H)?(?:[0-9]+M)?(?:[0-9]+(?:\.[0-9]{1,7})?S)?)?\z'
$script:ClockJobDurationPattern = '\A(?:[0-9]+\.)?[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?\z'

# The instant of MeasuredRecovery: the letter Z, at most seven fractional digits; a private copy, because the export list of MeasuredRecovery.psm1 is pinned.
$script:InstantPattern = [regex]::new('\A(?<head>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.(?<fraction>[0-9]{1,7}))?Z\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

# The words that a reader gives back: how a search ended, how a job was found and the gaps that a list read leaves in the evidence.
$script:OutcomeFound = 'found'
$script:OutcomeNotFound = 'not-found'
$script:OutcomeAmbiguous = 'ambiguous'
$script:OutcomeInputFormat = 'input-format'
$script:DiscoveryExplicit = 'explicit'
$script:DiscoveryList = 'list'
$script:GapPageBound = 'page-bound'
$script:GapPageRefused = 'page-refused'
$script:GapPageFailed = 'page-failed'
$script:DurationIsoWord = 'iso8601'
$script:DurationClockWord = 'timespan'

# The shape of a word of an API that may be written down (a status, a service code, a tier) and what is written instead of a word that cannot be, or is not there.
$script:WordPattern = '\A[A-Za-z][A-Za-z0-9_.\-]{0,63}\z'
$script:AbsentToken = 'none'
$script:UnreadableToken = 'unreadable'
$script:UnknownStatusToken = 'unknown'

# The reads. The one filter that the service accepted; a time-window filter was never shown to be honoured, so none is ever sent and every candidate is selected again on the client.
$script:RestoreOperation = 'Restore'
$script:RestoreFilter = "operation eq 'Restore'"
$script:FilterParameter = '$filter'

# An id goes into a uri only when it is not longer than the bound and each of its segments is made of letters, digits, hyphens, underscores, dots and semicolons, never empty and never only
# dots. After the vault an id has a shape: a fixed word, compared ignoring letter case, or the place of a name.
$script:MaxIdLength = 1024
$script:SafeSegmentPattern = '\A[A-Za-z0-9_.;\-]+\z'
$script:DotsOnlyPattern = '\A\.+\z'
$script:NamePlace = '*'
$script:BackupJobsSegment = 'backupJobs'
$script:BackupInstancesSegment = 'backupInstances'
$script:ProtectedItemsSegment = 'protectedItems'
$script:RecoveryPointsSegment = 'recoveryPoints'
$script:ReplicationJobsSegment = 'replicationJobs'
$script:ReplicationItemsSegment = 'replicationProtectedItems'
$script:IdShape = @{
    backupJob           = [string[]]@($script:BackupJobsSegment, $script:NamePlace)
    backupPoint         = [string[]]@('backupFabrics', $script:NamePlace, 'protectionContainers', $script:NamePlace, $script:ProtectedItemsSegment, $script:NamePlace, $script:RecoveryPointsSegment, $script:NamePlace)
    dataProtectionPoint = [string[]]@($script:BackupInstancesSegment, $script:NamePlace, $script:RecoveryPointsSegment, $script:NamePlace)
    replicationJob      = [string[]]@($script:ReplicationJobsSegment, $script:NamePlace)
}

# The members of a job by path kind, all of them under properties: its start, its end, its duration, its status, the operation that it ran and what it ran on (a Backup vault job names the
# operation in operationCategory and is matched by its source recovery point, not by a name; a replication job has no duration and no operation, names its status in state and is matched by the
# name of its target).
$script:JobMember = @{
    ($script:PathBackup)         = @{ Start = 'startTime'; End = 'endTime'; Duration = 'duration'; Status = 'status'; Operation = 'operation'; Entity = 'entityFriendlyName' }
    ($script:PathDataProtection) = @{ Start = 'startTime'; End = 'endTime'; Duration = 'duration'; Status = 'status'; Operation = 'operationCategory'; Entity = $null }
    ($script:PathSiteRecovery)   = @{ Start = 'startTime'; End = 'endTime'; Duration = $null; Status = 'state'; Operation = $null; Entity = 'targetObjectName' }
}

# The source recovery point of a Backup vault job (extendedInfo.sourceRecoverPoint: its id and its time) and the backup instance that the job names.
$script:SourcePointPath = [string[]]@('extendedInfo', 'sourceRecoverPoint')
$script:SourcePointIdMember = 'recoveryPointID'
$script:SourcePointTimeMember = 'recoveryPointTime'
$script:SourcePointTimeField = (@($script:SourcePointPath) + $script:SourcePointTimeMember) -join '.'
$script:InstanceIdMember = 'backupInstanceId'

# The replication RPO of a replicated item: the members that hold it under properties.providerSpecificDetails, and the words that say which of the two reads of a Site Recovery observation are wanted.
$script:ReplicationDetailsMember = 'providerSpecificDetails'
$script:RpoMember = 'rpoInSeconds'
$script:RpoTimeMember = 'lastRpoCalculatedTime'
$script:WantJob = 'job'
$script:WantRpo = 'rpo'
$script:OutcomeSkipped = 'skipped'

# The members of a recovery point of Azure Backup, under properties: the two spellings of its time (the first that can be read is used), the word of its type and the two lists of tiers,
# whose entries name their tier in type.
$script:PointTimeMember = [string[]]@('recoveryPointTime', 'recoveryPointTimeInUTC')
$script:PointTypeMember = 'recoveryPointType'
$script:PointTierMember = [string[]]@('recoveryPointTierDetails', 'recoveryPointDataStoresDetails')
$script:TierWordMember = 'type'

# The run. The decimals of a number of seconds that is written; the stage, the class, the maturity and the version of a result; the states of a coverage and the unit of its scope; the options (a text of at
# most 512 characters, whole numbers inside a range, the default lookback); the sources that can decide the vault; the HTTP status of a missing role; the timers that Get-ForgeTimerMeasurements copies from
# Context.Restore.Timings; the findings that a result can carry (no name of anything in any of them).
$script:SecondsDecimals = 3
$script:ResultStage = 'score'
$script:ResultClass = 'metrics-collector'
$script:ResultMaturity = 'ga'
$script:ResultVersion = '1.0.0'
$script:CoverageComplete = 'complete'
$script:CoveragePartial = 'partial'
$script:CoverageUnavailable = 'unavailable'
$script:CoverageNotApplicable = 'not-applicable'
$script:ScopeUnit = 'field'
$script:MaxJobResourceIdLength = 512
$script:DefaultLookbackMinutes = 480
$script:LookbackMinutesRange = [int[]]@(1, 1440)
$script:TimeoutMinutesRange = [int[]]@(1, 240)
$script:VaultSourceRefs = 'restored-refs'
$script:VaultSourceJob = 'job-resource-id'
$script:VaultSourcePoint = 'recovery-point'
$script:ForbiddenStatus = 403
$script:NotFoundStatusToken = '404'
$script:TimerMember = [ordered]@{ ($script:ClockName.Requested) = $script:TimingMember.Requested; ($script:ClockName.DataReady) = $script:TimingMember.DataReady }
$script:PathApiVersion = @{ ($script:PathBackup) = $script:BackupApiVersion; ($script:PathDataProtection) = $script:DataProtectionApiVersion; ($script:PathSiteRecovery) = $script:SiteRecoveryApiVersion }
$script:PathNamespace = @{ ($script:PathBackup) = $script:RecoveryServicesNamespace; ($script:PathDataProtection) = $script:DataProtectionNamespace; ($script:PathSiteRecovery) = $script:RecoveryServicesNamespace }
$script:FindingSeverityHigh = 'high'
$script:FindingSeverityInfo = 'info'
$script:FindingCategoryRecovery = 'recovery'
$script:FindingCategoryConfiguration = 'configuration'
$script:FindingJobFailedId = 'job-failed'
$script:FindingJobFailedTitle = 'The platform job of the restore ended in the failed state.'
$script:FindingJobFailedRemediation = 'Read the error details of the job in the vault, correct the cause and restore again.'
$script:FindingRoleMissingId = 'role-missing'
$script:FindingRoleMissingRemediation = 'Assign the built-in role at the scope of the vault.'

# ---- end of the constants block ----

function Get-CollectorMember {
    # The member of a dictionary or an object, or $null when it is absent or the holder is no record (a null and an absent member read alike). A list value stays a list.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $dictionary = [System.Collections.IDictionary]$InputObject
        if ($dictionary.Contains($Name)) { return , $dictionary[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function ConvertTo-UtcInstant {
    # The instant of a value as a [datetimeoffset] in UTC, or $null when the value is none: the stage-result contract text (the letter Z, at most seven fractional digits), a [datetimeoffset] and a
    # [datetime] of the kind Utc (as it is) or Local (converted). An Unspecified kind, an offset in the text and every other type are none: a collector never guesses.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Utc) { return [datetimeoffset]::new($Value) }
        if ($Value.Kind -eq [System.DateTimeKind]::Local) { return [datetimeoffset]::new($Value.ToUniversalTime()) }
        return $null
    }
    if ($Value -isnot [string]) { return $null }
    $match = $script:InstantPattern.Match($Value)
    if (-not $match.Success) { return $null }
    $normalized = $match.Groups['head'].Value + '.' + $match.Groups['fraction'].Value.PadRight(7, '0') + 'Z'
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParseExact($normalized, "yyyy-MM-dd'T'HH:mm:ss.fffffffK", $script:Invariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed }
    $null
}

function ConvertTo-JobDuration {
    # The duration that a platform job reports, or $null: text only, ISO 8601 with at most seven fractional digits on the seconds (converted by XmlConvert after an anchored match) or
    # [d.]hh:mm:ss[.fffffff] (parsed with the format c and the invariant culture). It is never ConvertTo-RecoveryDuration, whose grammar is for manifest targets and refuses PT41M12.2284175S.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string]) { return $null }
    if ($Value -cmatch $script:IsoJobDurationPattern) {
        try { return [System.Xml.XmlConvert]::ToTimeSpan($Value) }
        catch [System.OverflowException] { return $null }
        catch [System.FormatException] { return $null }
    }
    if ($Value -cmatch $script:ClockJobDurationPattern) {
        $span = [timespan]::Zero
        if ([timespan]::TryParseExact($Value, 'c', $script:Invariant, [ref]$span)) { return $span }
    }
    $null
}

function Get-ConsistencyWord {
    # The consistency word of the restore-provider-result contract for a REST recovery point type of Azure Backup, compared exactly; any other word is unknown.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Word)

    $found = $null
    if ($Word -is [string] -and $script:ConsistencyWord.TryGetValue($Word, [ref]$found)) { return $found }
    $script:UnknownWord
}

function Get-JobStateWord {
    # What the status word of a job means (finished, in-progress, failed, cancelled or other), by the table of the path kind and compared exactly.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Kind, [AllowNull()][object]$Status)

    $found = $null
    if ($Status -is [string] -and $script:StateTable[$Kind].TryGetValue($Status, [ref]$found)) { return $found }
    $script:OtherState
}

function Get-Sha256Prefix {
    # The first 12 lower-case hexadecimal characters of the SHA-256 of the UTF-8 bytes of a text: the only trace of a job id or a recovery point id that a result or a file keeps.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text))
    (-join ($hash | ForEach-Object { $_.ToString('x2', $script:Invariant) })).Substring(0, $script:HashPrefixLength)
}

function ConvertFrom-NextLink {
    # A next link taken apart into what Invoke-ScanAzRest takes: the path and the api-version of the REQUEST as the uri, and every other query parameter as UriParameter. The host of the
    # answer is never used. A link is refused ($null: a gap in the evidence, never a follow) when it is no https URL, holds a control character, a space, a backslash or a fragment, has a
    # path other than the requested one (compared ignoring letter case, as an id is), an api-version other than the constant, no api-version or two, or repeats a parameter.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$NextLink,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiVersion
    )

    if ($NextLink -isnot [string] -or $NextLink.Length -eq 0) { return $null }
    if ([regex]::IsMatch($NextLink, '[\x00-\x20\x7f\\]')) { return $null }
    $parts = [regex]::Match($NextLink, '\Ahttps://(?<authority>[^/?#]+)(?<path>/[^?#]*)\?(?<query>[^#]*)\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $parts.Success) { return $null }
    if (-not [string]::Equals($parts.Groups['path'].Value, $Path, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $version = $null
    $parameter = @{}
    foreach ($pair in $parts.Groups['query'].Value.Split('&')) {
        $index = $pair.IndexOf('=', [System.StringComparison]::Ordinal)
        if ($index -lt 1) { return $null }
        $name = [System.Uri]::UnescapeDataString($pair.Substring(0, $index))
        $value = [System.Uri]::UnescapeDataString($pair.Substring($index + 1))
        if ([string]::Equals($name, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($null -ne $version) { return $null }
            $version = $value
            continue
        }
        if ($parameter.ContainsKey($name)) { return $null }
        $parameter[$name] = $value
    }
    if ($null -eq $version -or -not [string]::Equals($version, $ApiVersion, [System.StringComparison]::Ordinal)) { return $null }
    [pscustomobject]@{ Uri = ($Path + '?api-version=' + $ApiVersion); UriParameter = $parameter }
}

function ConvertTo-ArmIdPart {
    # An ARM resource id taken apart into its first nine segments (subscription, resource group, namespace, type, name) and the rest, or $null when it does not have them all. The fixed
    # words are compared ignoring letter case, as the services spell them differently; the names are returned as written.
    [CmdletBinding()]
    param([AllowNull()][object]$Id)

    if ($Id -isnot [string] -or $Id.Length -eq 0) { return $null }
    $segment = $Id.Split('/')
    if ($segment.Count -lt 9 -or $segment[0].Length -ne 0) { return $null }
    $ignore = [System.StringComparison]::OrdinalIgnoreCase
    if (-not [string]::Equals($segment[1], 'subscriptions', $ignore) -or -not [string]::Equals($segment[3], 'resourceGroups', $ignore) -or -not [string]::Equals($segment[5], 'providers', $ignore)) { return $null }
    foreach ($index in 2, 4, 6, 7, 8) { if ($segment[$index].Length -eq 0) { return $null } }
    [pscustomobject]@{
        Subscription  = $segment[2]
        ResourceGroup = $segment[4]
        Namespace     = $segment[6]
        Type          = $segment[7]
        Name          = $segment[8]
        Rest          = [string[]]@($segment | Select-Object -Skip 9)
        VaultId       = ($segment[0..8] -join '/')
    }
}

function Get-VaultKind {
    <#
    .SYNOPSIS
        The kind of a vault, read from the namespace and the type of its id as whole path segments.

    .DESCRIPTION
        Returns recovery-services (Microsoft.RecoveryServices, vaults), backup-vault (Microsoft.DataProtection, backupVaults), other (any other well-formed resource id) or none (no id, or a
        text that is no resource id). The id may be the id of the vault or of anything below it (a job, a recovery point). The namespace and the type are compared as whole segments,
        ordinally and ignoring letter case (a resource id is case-insensitive); never a substring of the id, whose names may hold any of these words, and a segment with an invisible
        character in it is another segment. Pure: no call and no clock.

    .PARAMETER VaultId
        The ARM resource id.

    .EXAMPLE
        Get-VaultKind -VaultId '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.DataProtection/backupVaults/bv'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$VaultId)

    $part = ConvertTo-ArmIdPart -Id $VaultId
    if ($null -eq $part) { return $script:KindNone }
    $ignore = [System.StringComparison]::OrdinalIgnoreCase
    if ([string]::Equals($part.Namespace, $script:RecoveryServicesNamespace, $ignore) -and [string]::Equals($part.Type, $script:RecoveryServicesType, $ignore)) { return $script:KindRecoveryServices }
    if ([string]::Equals($part.Namespace, $script:DataProtectionNamespace, $ignore) -and [string]::Equals($part.Type, $script:BackupVaultType, $ignore)) { return $script:KindBackupVault }
    $script:KindOther
}

function Get-ProviderTimingGap {
    <#
    .SYNOPSIS
        Which of the job clock, the recovery point time and the replication RPO the provider result lacks.

    .DESCRIPTION
        Takes Context.Restore (an object or a dictionary; null is allowed). JobClock is true when either job timing (Timings.jobStartedAt, Timings.jobCompletedAt) is not an instant that
        Get-MeasuredRecovery would accept: absent, empty, a word, a number, a date of the kind Unspecified, text with an offset. RecoveryPointTime is true when RecoveryPoint.createdAt is
        not an instant. ReplicationRpo is true when RecoveryPoint.source is the word azure-site-recovery, compared exactly: a collector cannot see whether the Stage 2 result holds a
        replication.rpo, so it reads one whenever the point lives in Site Recovery (a duplicate is harmless). When nothing is lacking a collector makes no call. Pure.

    .PARAMETER Restore
        Context.Restore.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Restore)

    $timing = Get-CollectorMember -InputObject $Restore -Name 'Timings'
    $point = Get-CollectorMember -InputObject $Restore -Name 'RecoveryPoint'
    $started = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $timing -Name $script:TimingMember.JobStarted)
    $completed = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $timing -Name $script:TimingMember.JobCompleted)
    $created = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $point -Name 'createdAt')
    $source = Get-CollectorMember -InputObject $point -Name 'source'
    [pscustomobject][ordered]@{
        JobClock          = ($null -eq $started -or $null -eq $completed)
        RecoveryPointTime = ($null -eq $created)
        ReplicationRpo    = ($source -is [string] -and [string]::Equals($source, $script:SiteRecoverySource, [System.StringComparison]::Ordinal))
    }
}

function Initialize-ReadState {
    # The record that one reader fills while it reads: the answers it got, the pages and the list entries among them, the gaps in what it read and, when a read failed, the two tokens of the failure.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    @{ Reads = 0; Pages = 0; Seen = 0; Gap = [System.Collections.Generic.List[string]]::new(); Failure = $null }
}

function Merge-ReadState {
    # Adds the answers, the pages, the gaps and the failure of a second read state to the first. The entries seen are not added: they belong to the list that counted them.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][hashtable]$Other)

    $State['Reads'] += $Other['Reads']
    $State['Pages'] += $Other['Pages']
    foreach ($gap in $Other['Gap']) { $State['Gap'].Add($gap) }
    if ($null -ne $Other['Failure']) { $State['Failure'] = $Other['Failure'] }
}

function Test-CollectorRecord {
    # True for a record of an answer: an object or a dictionary, never a text, a number or a list.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]
}

function Get-FailureToken {
    # A failed read as two tokens, its HTTP status and its service code, and nothing else: the message of an error may hold a name.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Failure)

    $status = Get-CollectorMember -InputObject $Failure -Name 'StatusCode'
    $service = Get-CollectorMember -InputObject $Failure -Name 'ServiceErrorCode'
    $statusToken = if ($status -is [int]) { $status.ToString($script:Invariant) } else { $script:UnknownStatusToken }
    $serviceToken = $script:UnreadableToken
    if ($null -eq $service -or ($service -is [string] -and $service.Length -eq 0)) { $serviceToken = $script:AbsentToken }
    elseif ($service -is [string] -and $service -cmatch $script:WordPattern) { $serviceToken = $service }
    [pscustomobject][ordered]@{ StatusCode = $statusToken; ServiceCode = $serviceToken }
}

function Invoke-CollectorRead {
    # One GET through the wrapper, with its default method and never another. The answer is counted. A 403 and the deadline go up to the caller, which names the missing role or reports the timeout; any other
    # failure of the service is kept in the state as two tokens and the read gives no answer. Nothing is retried, and no message of an error is kept.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$UriParameter = @{}
    )

    $argument = @{ Context = $Context; Uri = $Uri }
    if ($UriParameter.Count -gt 0) { $argument['UriParameter'] = $UriParameter }
    try { $answer = Invoke-ScanAzRest @argument }
    catch {
        $failure = $_.Exception
        if ($failure -isnot [ScanAzRestFailed] -or $failure.StatusCode -eq 403) { throw }
        $State['Failure'] = Get-FailureToken -Failure $failure
        return [pscustomobject]@{ Ok = $false; Answer = $null }
    }
    $State['Reads']++
    [pscustomobject]@{ Ok = $true; Answer = $answer }
}

function ConvertTo-ItemList {
    # The entries of the value member of a list answer; an answer with no list there has none. An entry that is no record is kept, because it is counted.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Answer)

    $value = Get-CollectorMember -InputObject $Answer -Name 'value'
    if ($value -isnot [System.Collections.IList]) { return , [object[]]@() }
    , [object[]]@($value)
}

function Read-CollectorList {
    # The entries of a list, page by page. The first page is the request; each next page is the next link of the one before, under the rule of ConvertFrom-NextLink, up to the page bound. What ends a read early
    # is recorded as a gap and never ignored: a bound that was reached, a link that the rule refused and a page that failed (a 403 and the deadline go up).
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiVersion,
        [Parameter(Mandatory)][int]$MaxPage,
        [hashtable]$UriParameter = @{}
    )

    $entry = [System.Collections.Generic.List[object]]::new()
    $uri = $Path + '?api-version=' + $ApiVersion
    $parameter = $UriParameter
    $page = 0
    while ($true) {
        $read = Invoke-CollectorRead -Context $Context -State $State -Uri $uri -UriParameter $parameter
        if (-not $read.Ok) {
            if ($page -gt 0) { $State['Gap'].Add($script:GapPageFailed) }
            break
        }
        $page++
        $State['Pages']++
        foreach ($item in (ConvertTo-ItemList -Answer $read.Answer)) {
            $entry.Add($item)
            $State['Seen']++
        }
        $link = Get-CollectorMember -InputObject $read.Answer -Name 'nextLink'
        if ($null -eq $link -or ($link -is [string] -and $link.Length -eq 0)) { break }
        if ($page -ge $MaxPage) {
            $State['Gap'].Add($script:GapPageBound)
            break
        }
        $next = ConvertFrom-NextLink -NextLink $link -Path $Path -ApiVersion $ApiVersion
        if ($null -eq $next) {
            $State['Gap'].Add($script:GapPageRefused)
            break
        }
        $uri = $next.Uri
        $parameter = $next.UriParameter
    }
    , $entry.ToArray()
}

function Test-SafeArmId {
    # True when an id may go into a uri as it is: text that starts with a slash, is not longer than the bound and whose segments are all made of letters, digits, hyphens, underscores, dots and semicolons,
    # none empty and none only dots. The wrapper refuses nine characters; this refuses every other one that a name of the services does not hold.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Id)

    if ($Id -isnot [string] -or $Id.Length -eq 0 -or $Id.Length -gt $script:MaxIdLength -or -not $Id.StartsWith('/', [System.StringComparison]::Ordinal)) { return $false }
    foreach ($segment in $Id.Substring(1).Split('/')) {
        if ($segment -cnotmatch $script:SafeSegmentPattern -or $segment -cmatch $script:DotsOnlyPattern) { return $false }
    }
    $true
}

function Test-IdTail {
    # True when the segments after the vault are exactly the shape: the fixed words at their places, compared ignoring letter case, and a name in every other place.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Rest,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Shape
    )

    if ($Rest.Count -ne $Shape.Count) { return $false }
    for ($index = 0; $index -lt $Shape.Count; $index++) {
        $fixed = -not [string]::Equals($Shape[$index], $script:NamePlace, [System.StringComparison]::Ordinal)
        if ($fixed -and -not [string]::Equals($Rest[$index], $Shape[$index], [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    $true
}

function Get-ShapedId {
    # The parts of an id (ConvertTo-ArmIdPart) when the id is safe, belongs to a vault of the kind and has exactly the shape after the vault (no shape: the id is the id of the vault); otherwise $null.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Id,
        [Parameter(Mandatory)][string]$Kind,
        [AllowEmptyCollection()][string[]]$Shape = @()
    )

    if (-not (Test-SafeArmId -Id $Id)) { return $null }
    if (-not [string]::Equals((Get-VaultKind -VaultId $Id), $Kind, [System.StringComparison]::Ordinal)) { return $null }
    $part = ConvertTo-ArmIdPart -Id $Id
    if ($null -eq $part -or -not (Test-IdTail -Rest $part.Rest -Shape $Shape)) { return $null }
    $part
}

function Get-NameAfterSegment {
    # The name that follows a fixed word in the segments of an id (the word is compared ignoring letter case), or $null when the word is not there or nothing follows it.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Id, [Parameter(Mandatory)][string]$Segment)

    if ($Id -isnot [string]) { return $null }
    $part = $Id.Split('/')
    for ($index = 0; $index -lt ($part.Count - 1); $index++) {
        if (-not [string]::Equals($part[$index], $Segment, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($part[$index + 1].Length -gt 0) { return $part[$index + 1] }
        return $null
    }
    $null
}

function Get-ProtectedItemName {
    # The name of the protected item inside a recovery point id: the last semicolon segment of the segment after the word protectedItems (VM;iaasvmcontainerv2;group;machine gives machine), or $null.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$RecoveryPointId)

    $name = Get-NameAfterSegment -Id $RecoveryPointId -Segment $script:ProtectedItemsSegment
    if ($null -eq $name) { return $null }
    $last = $name.Split(';')[-1]
    if ($last.Length -gt 0) { return $last }
    $null
}

function Get-CandidateStart {
    # The start of a job when its operation and its start allow it to be the restore: the operation is the restore word, compared exactly, and the start can be read and is not before the earliest start.
    # Otherwise $null. What the job ran on is not looked at here: it is the match of each path kind.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Properties,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][datetimeoffset]$Earliest
    )

    $member = $script:JobMember[$Kind]
    if ($null -ne $member.Operation) {
        $operation = Get-CollectorMember -InputObject $Properties -Name $member.Operation
        if ($operation -isnot [string] -or -not [string]::Equals($operation, $script:RestoreOperation, [System.StringComparison]::Ordinal)) { return $null }
    }
    $started = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $Properties -Name $member.Start)
    if ($null -eq $started -or $started -lt $Earliest) { return $null }
    $started
}

function Get-EarliestStart {
    # The earliest start that a candidate may have: the request instant minus the skew, or, when the request instant is unknown, now minus the lookback; $null when neither can be worked out.
    [CmdletBinding()]
    param([AllowNull()][object]$RequestedAt, [AllowNull()][object]$Now, [AllowNull()][object]$LookbackMinutes)

    $requested = ConvertTo-UtcInstant -Value $RequestedAt
    if ($null -ne $requested) { return $requested.AddSeconds(-$script:StartSkewSeconds) }
    $current = ConvertTo-UtcInstant -Value $Now
    $minutes = ConvertTo-ScanDouble -Value $LookbackMinutes
    if ($null -eq $current -or $null -eq $minutes -or $minutes -le 0) { return $null }
    $current.AddMinutes(-$minutes)
}

function Select-RestoreJob {
    # Which of the candidates is the restore. The pool is the candidates that start at or after the request instant, or all of them when that instant is unknown or none does; the earliest of the pool is
    # taken, unless the next one of the pool starts within the ambiguity bound (inclusive) of it: then the pick is ambiguous, nothing is taken, and the count is the candidates within that bound.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyCollection()][object[]]$Candidate = @(), [AllowNull()][object]$RequestedAt = $null)

    if ($Candidate.Count -eq 0) { return [pscustomobject]@{ Chosen = $null; Candidates = 0; Ambiguous = 0 } }
    $ordered = @($Candidate | Sort-Object -Property @{ Expression = { $_.StartedAt.UtcTicks } })
    $requested = ConvertTo-UtcInstant -Value $RequestedAt
    $pool = $ordered
    if ($null -ne $requested) {
        $after = @($ordered | Where-Object { $_.StartedAt -ge $requested })
        if ($after.Count -gt 0) { $pool = $after }
    }
    $bound = $script:AmbiguitySeconds * [timespan]::TicksPerSecond
    $first = $pool[0].StartedAt.UtcTicks
    $near = @($pool | Where-Object { ($_.StartedAt.UtcTicks - $first) -le $bound })
    if ($near.Count -ge 2) { return [pscustomobject]@{ Chosen = $null; Candidates = $ordered.Count; Ambiguous = $near.Count } }
    [pscustomobject]@{ Chosen = $pool[0]; Candidates = $ordered.Count; Ambiguous = 0 }
}

function Get-EmptyJobFact {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    [pscustomobject][ordered]@{
        State = $null; StartedAt = $null; EndedAt = $null; CompletedAt = $null; DurationSeconds = $null
        DurationFormat = $script:AbsentToken; DurationConsistent = $null; StatusToken = $script:AbsentToken; FieldsRead = [string[]]@()
    }
}

function Get-JobFact {
    # What the rules read out of the properties of one job: its two instants, the state that its status word means, the completion (the end, for a finished job only), the duration (completion minus start),
    # the format of the duration text that the job reported and whether that text agrees with the duration within the tolerance, the status as a token, and the names of the members that were read.
    # A time that is missing or cannot be read stays $null: it is never now and never a guess.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Properties, [Parameter(Mandatory)][string]$Kind)

    $member = $script:JobMember[$Kind]
    $read = [System.Collections.Generic.List[string]]::new()
    $started = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $Properties -Name $member.Start)
    if ($null -ne $started) { $read.Add($member.Start) }
    $ended = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $Properties -Name $member.End)
    if ($null -ne $ended) { $read.Add($member.End) }
    $status = Get-CollectorMember -InputObject $Properties -Name $member.Status
    $isWord = $status -is [string] -and $status -cmatch $script:WordPattern
    $token = if ($null -eq $status) { $script:AbsentToken } elseif ($isWord) { $status } else { $script:UnreadableToken }
    if ($isWord) { $read.Add($member.Status) }
    $state = Get-JobStateWord -Kind $Kind -Status $status
    $completed = if ($state -ceq $script:StateFinished) { $ended } else { $null }
    $elapsed = $null
    if ($null -ne $completed -and $null -ne $started -and $completed -ge $started) { $elapsed = $completed - $started }
    $text = if ($null -ne $member.Duration) { Get-CollectorMember -InputObject $Properties -Name $member.Duration } else { $null }
    $span = ConvertTo-JobDuration -Value $text
    $format = $script:DurationClockWord
    if ($null -eq $text) { $format = $script:AbsentToken }
    elseif ($null -eq $span) { $format = $script:UnreadableToken }
    elseif ($text -cmatch $script:IsoJobDurationPattern) { $format = $script:DurationIsoWord }
    if ($null -ne $span) { $read.Add($member.Duration) }
    $consistent = $null
    if ($null -ne $elapsed -and $null -ne $span) { $consistent = [math]::Abs($span.Ticks - $elapsed.Ticks) -le ($script:DurationToleranceSeconds * [timespan]::TicksPerSecond) }
    [pscustomobject][ordered]@{
        State              = $state
        StartedAt          = $started
        EndedAt            = $ended
        CompletedAt        = $completed
        DurationSeconds    = $(if ($null -ne $elapsed) { [math]::Round($elapsed.TotalSeconds, $script:SecondsDecimals) } else { $null })
        DurationFormat     = $format
        DurationConsistent = $consistent
        StatusToken        = $token
        FieldsRead         = [string[]]$read.ToArray()
    }
}

function ConvertTo-JobObservation {
    # The answer of a job reader: how the search ended, how the job was found, the facts of the job when there is one, and the counts of the read. It holds no id and no name of anything.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Outcome,
        [Parameter(Mandatory)][string]$Discovery,
        [Parameter(Mandatory)][hashtable]$State,
        [AllowNull()][object]$Fact = $null,
        [AllowNull()][object]$PointTime = $null,
        [AllowNull()][object]$Rpo = $null,
        [AllowNull()][object]$JobId = $null,
        [int]$Candidates = 0,
        [int]$Ambiguous = 0
    )

    $fact = if ($null -ne $Fact) { $Fact } else { Get-EmptyJobFact }
    $field = [string[]]@($fact.FieldsRead)
    if ($null -ne $PointTime) { $field = [string[]]($field + $script:SourcePointTimeField) }
    if ($null -ne $Rpo) { $field = [string[]]($field + @($Rpo.FieldsRead)) }
    [pscustomobject][ordered]@{
        Outcome            = $Outcome
        Discovery          = $Discovery
        State              = $fact.State
        StartedAt          = $fact.StartedAt
        EndedAt            = $fact.EndedAt
        CompletedAt        = $fact.CompletedAt
        DurationSeconds    = $fact.DurationSeconds
        DurationFormat     = $fact.DurationFormat
        DurationConsistent = $fact.DurationConsistent
        StatusToken        = $fact.StatusToken
        FieldsRead         = $field
        PointTime          = $PointTime
        JobIdSha256        = $(if ($JobId -is [string] -and $JobId.Length -gt 0) { Get-Sha256Prefix -Text $JobId } else { $null })
        RpoOutcome         = $(if ($null -ne $Rpo) { $Rpo.Outcome } else { $script:OutcomeSkipped })
        RpoSeconds         = $(if ($null -ne $Rpo) { $Rpo.Seconds } else { $null })
        Reads              = $State['Reads']
        Pages              = $State['Pages']
        JobsSeen           = $State['Seen']
        Candidates         = $Candidates
        Ambiguous          = $Ambiguous
        Gaps               = [string[]]$State['Gap'].ToArray()
        Failure            = $State['Failure']
    }
}

function Get-NamedJobCandidate {
    # The entries of a job list that can be the restore job of a named entity: a record whose properties pass Get-CandidateStart and whose entity member (the friendly name of a Backup job, the target of a
    # replication job) equals the name, ignoring letter case. Each candidate is its start and its properties.
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [AllowEmptyCollection()][object[]]$Entry,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][datetimeoffset]$Earliest,
        [Parameter(Mandatory)][string]$Name
    )

    $entity = $script:JobMember[$Kind].Entity
    $candidate = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Entry) {
        $properties = Get-CollectorMember -InputObject $item -Name 'properties'
        if (-not (Test-CollectorRecord -Value $properties)) { continue }
        $started = Get-CandidateStart -Properties $properties -Kind $Kind -Earliest $Earliest
        if ($null -eq $started) { continue }
        $value = Get-CollectorMember -InputObject $properties -Name $entity
        if ($value -isnot [string] -or -not [string]::Equals($value, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $candidate.Add([pscustomobject]@{ StartedAt = $started; Properties = $properties; Id = (Get-CollectorMember -InputObject $item -Name 'id') })
    }
    , $candidate.ToArray()
}

function Get-BackupJobTiming {
    <#
    .SYNOPSIS
        The restore job of a Recovery Services vault: its start, its end, its duration and its status.

    .DESCRIPTION
        An explicit job id (Request.JobResourceId, a backupJobs id of a Recovery Services vault) is read alone with one GET and is the job, whatever it ran; any other shape is input-format and no call is made.
        Otherwise the jobs list of the vault is read, GET only, with the one filter that the service accepted (operation eq 'Restore'), no time-window filter, and followed by its next links up to the page bound.
        Every entry is selected again on the client: its operation is Restore (compared exactly), its start can be read and is not before the request instant minus the start skew (or now minus the lookback
        when the request instant is unknown), and its friendly name equals, ignoring letter case, the last semicolon segment of the protected item name inside the recovery point id. One candidate is used; of
        several the earliest start at or after the request instant is used; two that start within the ambiguity bound of each other are ambiguous and none is used. A time that is missing or cannot be
        read is left out, never now. A 403 and the deadline are not caught; another failure of the service is kept as two tokens.

    .PARAMETER Context
        The stage context; its DeadlineUtc stops a read before it starts.

    .PARAMETER Request
        VaultId (the id of a Recovery Services vault), JobResourceId (an explicit job id or null), RequestedAt (the request instant or null), RecoveryPointId (Restore.RecoveryPoint.id or null),
        LookbackMinutes (used only when RequestedAt is null) and Now (the one clock reading of the run, so that the reader reads no clock).

    .EXAMPLE
        Get-BackupJobTiming -Context $context -Request ([pscustomobject]@{ VaultId = $vaultId; JobResourceId = $null; RequestedAt = $requestedAt; RecoveryPointId = $pointId; LookbackMinutes = 480; Now = $now })
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Request
    )

    $state = Initialize-ReadState
    $kind = $script:PathBackup
    $explicit = Get-CollectorMember -InputObject $Request -Name 'JobResourceId'
    if ($null -ne $explicit) {
        if ($null -eq (Get-ShapedId -Id $explicit -Kind $script:KindRecoveryServices -Shape $script:IdShape.backupJob)) {
            return ConvertTo-JobObservation -Outcome $script:OutcomeInputFormat -Discovery $script:DiscoveryExplicit -State $state
        }
        $read = Invoke-CollectorRead -Context $Context -State $state -Uri ($explicit + '?api-version=' + $script:BackupApiVersion)
        $properties = if ($read.Ok) { Get-CollectorMember -InputObject $read.Answer -Name 'properties' } else { $null }
        if (-not (Test-CollectorRecord -Value $properties)) { return ConvertTo-JobObservation -Outcome $script:OutcomeNotFound -Discovery $script:DiscoveryExplicit -State $state }
        $state['Seen'] = 1
        return ConvertTo-JobObservation -Outcome $script:OutcomeFound -Discovery $script:DiscoveryExplicit -State $state -Fact (Get-JobFact -Properties $properties -Kind $kind) -JobId $explicit -Candidates 1
    }

    $vault = Get-ShapedId -Id (Get-CollectorMember -InputObject $Request -Name 'VaultId') -Kind $script:KindRecoveryServices
    $earliest = Get-EarliestStart -RequestedAt (Get-CollectorMember -InputObject $Request -Name 'RequestedAt') -Now (Get-CollectorMember -InputObject $Request -Name 'Now') -LookbackMinutes (Get-CollectorMember -InputObject $Request -Name 'LookbackMinutes')
    if ($null -eq $vault -or $null -eq $earliest) { return ConvertTo-JobObservation -Outcome $script:OutcomeInputFormat -Discovery $script:DiscoveryList -State $state }
    $name = Get-ProtectedItemName -RecoveryPointId (Get-CollectorMember -InputObject $Request -Name 'RecoveryPointId')
    if ($null -eq $name) { return ConvertTo-JobObservation -Outcome $script:OutcomeNotFound -Discovery $script:DiscoveryList -State $state }

    $entry = Read-CollectorList -Context $Context -State $state -Path ($vault.VaultId + '/' + $script:BackupJobsSegment) -ApiVersion $script:BackupApiVersion -MaxPage $script:MaxJobPages -UriParameter @{ $script:FilterParameter = $script:RestoreFilter }
    $candidate = Get-NamedJobCandidate -Entry $entry -Kind $kind -Earliest $earliest -Name $name
    $pick = Select-RestoreJob -Candidate $candidate -RequestedAt (Get-CollectorMember -InputObject $Request -Name 'RequestedAt')
    if ($pick.Ambiguous -gt 0) { return ConvertTo-JobObservation -Outcome $script:OutcomeAmbiguous -Discovery $script:DiscoveryList -State $state -Candidates $pick.Candidates -Ambiguous $pick.Ambiguous }
    if ($null -eq $pick.Chosen) { return ConvertTo-JobObservation -Outcome $script:OutcomeNotFound -Discovery $script:DiscoveryList -State $state }
    ConvertTo-JobObservation -Outcome $script:OutcomeFound -Discovery $script:DiscoveryList -State $state -Fact (Get-JobFact -Properties $pick.Chosen.Properties -Kind $kind) -JobId $pick.Chosen.Id -Candidates $pick.Candidates
}

function ConvertTo-PointObservation {
    # The answer of the recovery point reader: whether the point was read, its creation time, its consistency word, its tier words and the counts of the read. It holds no id and no name of anything.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][bool]$Found,
        [Parameter(Mandatory)][hashtable]$State,
        [AllowNull()][object]$CreatedAt = $null,
        [string]$Consistency = $script:UnknownWord,
        [AllowEmptyCollection()][string[]]$Tier = @(),
        [AllowEmptyCollection()][string[]]$FieldsRead = @()
    )

    [pscustomobject][ordered]@{
        Found       = $Found
        CreatedAt   = $CreatedAt
        Consistency = $Consistency
        Tier        = $Tier
        FieldsRead  = $FieldsRead
        Reads       = $State['Reads']
        Pages       = $State['Pages']
        Gaps        = [string[]]$State['Gap'].ToArray()
        Failure     = $State['Failure']
    }
}

function Get-PointTierWord {
    # The tier words of a recovery point of Azure Backup, once each and in the order they come: the type of each entry of the two tier lists, when it looks like a word of the API. The lists that gave a word are
    # named in the second output member.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Properties)

    $word = [System.Collections.Generic.List[string]]::new()
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($listName in $script:PointTierMember) {
        $entries = Get-CollectorMember -InputObject $Properties -Name $listName
        if ($entries -isnot [System.Collections.IList]) { continue }
        $before = $word.Count
        foreach ($entry in $entries) {
            $tier = Get-CollectorMember -InputObject $entry -Name $script:TierWordMember
            if ($tier -is [string] -and $tier -cmatch $script:WordPattern -and -not $word.Contains($tier)) { $word.Add($tier) }
        }
        if ($word.Count -gt $before) { $list.Add($listName) }
    }
    [pscustomobject]@{ Word = [string[]]$word.ToArray(); List = [string[]]$list.ToArray() }
}

function Get-PointFact {
    # What the rules read out of the properties of a recovery point: its time (the first spelling that can be read; a time that cannot be read stays $null), its type word, its tier words and the names of the
    # members that were read. The type is read only when the caller says that the kind of point documents one.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Properties, [switch]$UseType)

    $field = [System.Collections.Generic.List[string]]::new()
    $created = $null
    foreach ($name in $script:PointTimeMember) {
        $created = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $Properties -Name $name)
        if ($null -ne $created) {
            $field.Add($name)
            break
        }
    }
    $type = $null
    if ($UseType) {
        $type = Get-CollectorMember -InputObject $Properties -Name $script:PointTypeMember
        if ($type -is [string] -and $type -cmatch $script:WordPattern) { $field.Add($script:PointTypeMember) }
    }
    $tier = Get-PointTierWord -Properties $Properties
    foreach ($listName in $tier.List) { $field.Add($listName) }
    [pscustomobject]@{ CreatedAt = $created; Type = $type; Tier = $tier.Word; FieldsRead = [string[]]$field.ToArray() }
}

function Get-InstanceId {
    # The id of the backup instance inside the parts of a Backup vault recovery point id (backupInstances/<instance>/recoveryPoints/<point>).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Part)

    $Part.VaultId + '/' + $Part.Rest[0] + '/' + $Part.Rest[1]
}

function Read-BackupRecoveryPoint {
    # The recovery point of a Recovery Services vault, by one GET of its id.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$PointId
    )

    $read = Invoke-CollectorRead -Context $Context -State $State -Uri ($PointId + '?api-version=' + $script:BackupApiVersion)
    $properties = if ($read.Ok) { Get-CollectorMember -InputObject $read.Answer -Name 'properties' } else { $null }
    if (-not (Test-CollectorRecord -Value $properties)) { return ConvertTo-PointObservation -Found $false -State $State }
    $fact = Get-PointFact -Properties $properties -UseType
    ConvertTo-PointObservation -Found $true -State $State -CreatedAt $fact.CreatedAt -Consistency (Get-ConsistencyWord -Word $fact.Type) -Tier $fact.Tier -FieldsRead $fact.FieldsRead
}

function Read-DataProtectionRecoveryPoint {
    # The recovery point of a Backup vault, taken from the list of the recovery points of its backup instance (one GET and its next links up to the page bound) and selected on the client: the entry whose id
    # equals the id of the point or whose name equals its last segment, ignoring letter case. The consistency stays unknown: a Data Protection recovery point documents no consistency level, whatever its
    # type word says.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][pscustomobject]$Part,
        [Parameter(Mandatory)][string]$PointId
    )

    $entry = Read-CollectorList -Context $Context -State $State -Path ((Get-InstanceId -Part $Part) + '/' + $script:RecoveryPointsSegment) -ApiVersion $script:DataProtectionApiVersion -MaxPage $script:MaxRecoveryPointPages
    $ignore = [System.StringComparison]::OrdinalIgnoreCase
    foreach ($item in $entry) {
        $id = Get-CollectorMember -InputObject $item -Name 'id'
        $name = Get-CollectorMember -InputObject $item -Name 'name'
        $same = ($id -is [string] -and [string]::Equals($id, $PointId, $ignore)) -or ($name -is [string] -and [string]::Equals($name, $Part.Rest[3], $ignore))
        if (-not $same) { continue }
        $fact = Get-PointFact -Properties (Get-CollectorMember -InputObject $item -Name 'properties')
        return ConvertTo-PointObservation -Found $true -State $State -CreatedAt $fact.CreatedAt -Tier $fact.Tier -FieldsRead $fact.FieldsRead
    }
    ConvertTo-PointObservation -Found $false -State $State
}

function Get-RecoveryPointInfo {
    <#
    .SYNOPSIS
        The creation time, the consistency word and the tier words of a recovery point.

    .DESCRIPTION
        For a Recovery Services vault (Request.Kind recovery-services) the point is read by its id with one GET: recoveryPointTime, else recoveryPointTimeInUTC (the first that can be read; a time that cannot be
        read is left out, never guessed); recoveryPointType mapped by the exact word table (AppConsistent, FileSystemConsistent and CrashConsistent; any other word is unknown, never application); the type of
        every entry of recoveryPointTierDetails and recoveryPointDataStoresDetails when it looks like a word of the API. For a Backup vault (Request.Kind backup-vault) the recovery points of the backup instance
        are listed, GET only, up to the page bound, and the entry of the point is selected on the client; its time and its tier words are read and its consistency is unknown, because a Data Protection recovery
        point documents no consistency level. An id that is not safe, or not the id of a recovery point of that vault kind, is not read and Found is false. A 403 and the deadline are not caught; another failure
        of the service is kept as two tokens.

    .PARAMETER Context
        The stage context; its DeadlineUtc stops a read before it starts.

    .PARAMETER Request
        Kind (recovery-services or backup-vault) and RecoveryPointId (Restore.RecoveryPoint.id).

    .EXAMPLE
        Get-RecoveryPointInfo -Context $context -Request ([pscustomobject]@{ Kind = 'recovery-services'; RecoveryPointId = $pointId })
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Request
    )

    $state = Initialize-ReadState
    $kind = Get-CollectorMember -InputObject $Request -Name 'Kind'
    $pointId = Get-CollectorMember -InputObject $Request -Name 'RecoveryPointId'
    $ordinal = [System.StringComparison]::Ordinal
    if ($kind -is [string] -and [string]::Equals($kind, $script:KindRecoveryServices, $ordinal)) {
        if ($null -ne (Get-ShapedId -Id $pointId -Kind $script:KindRecoveryServices -Shape $script:IdShape.backupPoint)) { return Read-BackupRecoveryPoint -Context $Context -State $state -PointId $pointId }
    }
    elseif ($kind -is [string] -and [string]::Equals($kind, $script:KindBackupVault, $ordinal)) {
        $part = Get-ShapedId -Id $pointId -Kind $script:KindBackupVault -Shape $script:IdShape.dataProtectionPoint
        if ($null -ne $part) { return Read-DataProtectionRecoveryPoint -Context $Context -State $state -Part $part -PointId $pointId }
    }
    ConvertTo-PointObservation -Found $false -State $state
}

function Get-SourcePoint {
    # The recovery point that a Backup vault job names as its source (extendedInfo.sourceRecoverPoint): its id when that is a text that is not empty, and its time when it can be read.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Properties)

    $record = $Properties
    foreach ($segment in $script:SourcePointPath) { $record = Get-CollectorMember -InputObject $record -Name $segment }
    $id = Get-CollectorMember -InputObject $record -Name $script:SourcePointIdMember
    [pscustomobject]@{
        Id   = $(if ($id -is [string] -and $id.Length -gt 0) { $id } else { $null })
        Time = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $record -Name $script:SourcePointTimeMember)
    }
}

function Get-DataProtectionJobTiming {
    <#
    .SYNOPSIS
        The restore job of a Backup vault (Data Protection): its start, its end, its duration, its status and the time of its source recovery point.

    .DESCRIPTION
        An explicit job id (Request.JobResourceId, a backupJobs id of a Backup vault) is read alone with one GET and is the job, whatever it ran; any other shape is input-format and no call is made.
        Otherwise the jobs list of the vault is read, GET only, with no filter and no parameter (the list documents none) and followed by its next links up to the page bound. Every entry is selected on the
        client: its operationCategory is Restore (compared exactly; the operation member is not read), its start can be read and is not before the request instant minus the start skew (or now minus the lookback
        when the request instant is unknown), and it matches the restored recovery point: extendedInfo.sourceRecoverPoint.recoveryPointID equals its id (ignoring letter case) or, when the job names no recovery point,
        backupInstanceId equals the backup instance of the recovery point. One candidate is used; of several the earliest start at or after the request instant is used; two that start within the ambiguity bound
        of each other are ambiguous and none is used. A time that is missing or cannot be read is left out, never now. A 403 and the deadline are not caught; another failure of the service is kept as two tokens.

    .PARAMETER Context
        The stage context; its DeadlineUtc stops a read before it starts.

    .PARAMETER Request
        VaultId (the id of a Backup vault), JobResourceId (an explicit job id or null), RequestedAt (the request instant or null), RecoveryPointId (Restore.RecoveryPoint.id, a Backup vault recovery point id),
        LookbackMinutes (used only when RequestedAt is null) and Now (the one clock reading of the run, so that the reader reads no clock).

    .EXAMPLE
        Get-DataProtectionJobTiming -Context $context -Request ([pscustomobject]@{ VaultId = $vaultId; JobResourceId = $null; RequestedAt = $requestedAt; RecoveryPointId = $pointId; LookbackMinutes = 480; Now = $now })
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Request
    )

    $state = Initialize-ReadState
    $kind = $script:PathDataProtection
    $explicit = Get-CollectorMember -InputObject $Request -Name 'JobResourceId'
    if ($null -ne $explicit) {
        if ($null -eq (Get-ShapedId -Id $explicit -Kind $script:KindBackupVault -Shape $script:IdShape.backupJob)) {
            return ConvertTo-JobObservation -Outcome $script:OutcomeInputFormat -Discovery $script:DiscoveryExplicit -State $state
        }
        $read = Invoke-CollectorRead -Context $Context -State $state -Uri ($explicit + '?api-version=' + $script:DataProtectionApiVersion)
        $properties = if ($read.Ok) { Get-CollectorMember -InputObject $read.Answer -Name 'properties' } else { $null }
        if (-not (Test-CollectorRecord -Value $properties)) { return ConvertTo-JobObservation -Outcome $script:OutcomeNotFound -Discovery $script:DiscoveryExplicit -State $state }
        $state['Seen'] = 1
        return ConvertTo-JobObservation -Outcome $script:OutcomeFound -Discovery $script:DiscoveryExplicit -State $state -Fact (Get-JobFact -Properties $properties -Kind $kind) -PointTime (Get-SourcePoint -Properties $properties).Time -JobId $explicit -Candidates 1
    }

    $vault = Get-ShapedId -Id (Get-CollectorMember -InputObject $Request -Name 'VaultId') -Kind $script:KindBackupVault
    $earliest = Get-EarliestStart -RequestedAt (Get-CollectorMember -InputObject $Request -Name 'RequestedAt') -Now (Get-CollectorMember -InputObject $Request -Name 'Now') -LookbackMinutes (Get-CollectorMember -InputObject $Request -Name 'LookbackMinutes')
    if ($null -eq $vault -or $null -eq $earliest) { return ConvertTo-JobObservation -Outcome $script:OutcomeInputFormat -Discovery $script:DiscoveryList -State $state }
    $pointId = Get-CollectorMember -InputObject $Request -Name 'RecoveryPointId'
    $point = Get-ShapedId -Id $pointId -Kind $script:KindBackupVault -Shape $script:IdShape.dataProtectionPoint
    if ($null -eq $point) { return ConvertTo-JobObservation -Outcome $script:OutcomeNotFound -Discovery $script:DiscoveryList -State $state }
    $instanceId = Get-InstanceId -Part $point

    $entry = Read-CollectorList -Context $Context -State $state -Path ($vault.VaultId + '/' + $script:BackupJobsSegment) -ApiVersion $script:DataProtectionApiVersion -MaxPage $script:MaxJobPages
    $ignore = [System.StringComparison]::OrdinalIgnoreCase
    $candidate = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $entry) {
        $properties = Get-CollectorMember -InputObject $item -Name 'properties'
        if (-not (Test-CollectorRecord -Value $properties)) { continue }
        $started = Get-CandidateStart -Properties $properties -Kind $kind -Earliest $earliest
        if ($null -eq $started) { continue }
        $source = Get-SourcePoint -Properties $properties
        if ($null -ne $source.Id) { $same = [string]::Equals($source.Id, $pointId, $ignore) }
        else {
            $instance = Get-CollectorMember -InputObject $properties -Name $script:InstanceIdMember
            $same = $instance -is [string] -and [string]::Equals($instance, $instanceId, $ignore)
        }
        if ($same) { $candidate.Add([pscustomobject]@{ StartedAt = $started; Properties = $properties; PointTime = $source.Time; Id = (Get-CollectorMember -InputObject $item -Name 'id') }) }
    }
    $pick = Select-RestoreJob -Candidate $candidate.ToArray() -RequestedAt (Get-CollectorMember -InputObject $Request -Name 'RequestedAt')
    if ($pick.Ambiguous -gt 0) { return ConvertTo-JobObservation -Outcome $script:OutcomeAmbiguous -Discovery $script:DiscoveryList -State $state -Candidates $pick.Candidates -Ambiguous $pick.Ambiguous }
    if ($null -eq $pick.Chosen) { return ConvertTo-JobObservation -Outcome $script:OutcomeNotFound -Discovery $script:DiscoveryList -State $state }
    ConvertTo-JobObservation -Outcome $script:OutcomeFound -Discovery $script:DiscoveryList -State $state -Fact (Get-JobFact -Properties $pick.Chosen.Properties -Kind $kind) -PointTime $pick.Chosen.PointTime -JobId $pick.Chosen.Id -Candidates $pick.Candidates
}

function Read-SiteRecoveryJob {
    # The replication job of a Recovery Services vault, as the arguments of ConvertTo-JobObservation. An explicit replicationJobs id is read alone and is the job, whatever it ran. Otherwise the replication jobs
    # of the vault are listed (no filter, no parameter, the next links followed up to the page bound) and every entry is selected on the client: its start can be read and is not before the earliest start, and
    # its target is the replicated item named in the recovery point id, ignoring letter case.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][pscustomobject]$Request
    )

    $kind = $script:PathSiteRecovery
    $explicit = Get-CollectorMember -InputObject $Request -Name 'JobResourceId'
    if ($null -ne $explicit) {
        if ($null -eq (Get-ShapedId -Id $explicit -Kind $script:KindRecoveryServices -Shape $script:IdShape.replicationJob)) { return @{ Outcome = $script:OutcomeInputFormat; Discovery = $script:DiscoveryExplicit } }
        $read = Invoke-CollectorRead -Context $Context -State $State -Uri ($explicit + '?api-version=' + $script:SiteRecoveryApiVersion)
        $properties = if ($read.Ok) { Get-CollectorMember -InputObject $read.Answer -Name 'properties' } else { $null }
        if (-not (Test-CollectorRecord -Value $properties)) { return @{ Outcome = $script:OutcomeNotFound; Discovery = $script:DiscoveryExplicit } }
        $State['Seen'] = 1
        return @{ Outcome = $script:OutcomeFound; Discovery = $script:DiscoveryExplicit; Fact = (Get-JobFact -Properties $properties -Kind $kind); JobId = $explicit; Candidates = 1 }
    }

    $vault = Get-ShapedId -Id (Get-CollectorMember -InputObject $Request -Name 'VaultId') -Kind $script:KindRecoveryServices
    $earliest = Get-EarliestStart -RequestedAt (Get-CollectorMember -InputObject $Request -Name 'RequestedAt') -Now (Get-CollectorMember -InputObject $Request -Name 'Now') -LookbackMinutes (Get-CollectorMember -InputObject $Request -Name 'LookbackMinutes')
    if ($null -eq $vault -or $null -eq $earliest) { return @{ Outcome = $script:OutcomeInputFormat; Discovery = $script:DiscoveryList } }
    $name = Get-NameAfterSegment -Id (Get-CollectorMember -InputObject $Request -Name 'RecoveryPointId') -Segment $script:ReplicationItemsSegment
    if ($null -eq $name) { return @{ Outcome = $script:OutcomeNotFound; Discovery = $script:DiscoveryList } }

    $entry = Read-CollectorList -Context $Context -State $State -Path ($vault.VaultId + '/' + $script:ReplicationJobsSegment) -ApiVersion $script:SiteRecoveryApiVersion -MaxPage $script:MaxJobPages
    $candidate = Get-NamedJobCandidate -Entry $entry -Kind $kind -Earliest $earliest -Name $name
    $pick = Select-RestoreJob -Candidate $candidate -RequestedAt (Get-CollectorMember -InputObject $Request -Name 'RequestedAt')
    if ($pick.Ambiguous -gt 0) { return @{ Outcome = $script:OutcomeAmbiguous; Discovery = $script:DiscoveryList; Candidates = $pick.Candidates; Ambiguous = $pick.Ambiguous } }
    if ($null -eq $pick.Chosen) { return @{ Outcome = $script:OutcomeNotFound; Discovery = $script:DiscoveryList } }
    @{ Outcome = $script:OutcomeFound; Discovery = $script:DiscoveryList; Fact = (Get-JobFact -Properties $pick.Chosen.Properties -Kind $kind); JobId = $pick.Chosen.Id; Candidates = $pick.Candidates }
}

function Read-ReplicationRpo {
    # The replication RPO of the replicated item named in the recovery point id: the replicated items of the vault are listed (one GET and its next links up to the page bound), the entry whose name equals the
    # item, ignoring letter case, is the item, and rpoInSeconds of its provider-specific details is the RPO when it is a number that is not negative. lastRpoCalculatedTime counts among the fields read when it
    # can be read and never becomes a value. An item that is there with no RPO is found with no seconds, and an item that is not there is not found. The list has a read state of its own, so that its entries are
    # not counted as jobs.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$State,
        [AllowNull()][object]$Vault,
        [AllowNull()][object]$RecoveryPointId
    )

    $name = Get-NameAfterSegment -Id $RecoveryPointId -Segment $script:ReplicationItemsSegment
    if ($null -eq $Vault -or $null -eq $name) { return [pscustomobject]@{ Outcome = $script:OutcomeNotFound; Seconds = $null; FieldsRead = [string[]]@() } }
    $own = Initialize-ReadState
    $entry = Read-CollectorList -Context $Context -State $own -Path ($Vault.VaultId + '/' + $script:ReplicationItemsSegment) -ApiVersion $script:SiteRecoveryApiVersion -MaxPage $script:MaxRecoveryPointPages
    Merge-ReadState -State $State -Other $own
    foreach ($item in $entry) {
        $itemName = Get-CollectorMember -InputObject $item -Name 'name'
        if ($itemName -isnot [string] -or -not [string]::Equals($itemName, $name, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $details = Get-CollectorMember -InputObject (Get-CollectorMember -InputObject $item -Name 'properties') -Name $script:ReplicationDetailsMember
        $field = [System.Collections.Generic.List[string]]::new()
        $seconds = $null
        $value = ConvertTo-ScanDouble -Value (Get-CollectorMember -InputObject $details -Name $script:RpoMember)
        if ($null -ne $value -and $value -ge 0) {
            $seconds = [math]::Round($value, $script:SecondsDecimals)
            $field.Add($script:RpoMember)
        }
        if ($null -ne (ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $details -Name $script:RpoTimeMember))) { $field.Add($script:RpoTimeMember) }
        return [pscustomobject]@{ Outcome = $script:OutcomeFound; Seconds = $seconds; FieldsRead = [string[]]$field.ToArray() }
    }
    [pscustomobject]@{ Outcome = $script:OutcomeNotFound; Seconds = $null; FieldsRead = [string[]]@() }
}

function Get-SiteRecoveryJobTiming {
    <#
    .SYNOPSIS
        The replication job of a Recovery Services vault that replicates with Site Recovery, and the replication RPO of its replicated item.

    .DESCRIPTION
        Two reads, each wanted by name in Request.Want (the words job and rpo, compared exactly; absent means both; a word that is not one of the two is ignored). The job: an explicit replicationJobs id (Request.
        JobResourceId) is read alone with one GET and is the job, whatever it ran; any other shape is input-format and no call is made. Otherwise the replication jobs of the vault are listed, GET only, with no
        filter and no parameter and followed by their next links up to the page bound; every entry is selected on the client: its start can be read and is not before the request instant minus the start skew
        (or now minus the lookback), and its target is the replicated item of the recovery point id, ignoring letter case. One candidate is used; of several the earliest start at or after the request instant
        is used; two that start within the ambiguity bound of each other are ambiguous and none is used. The state is read from state (Succeeded is finished, Failed is failed, InProgress is in progress,
        anything else is other); a replication job has no duration, so none is read. The RPO: the replicated items of the vault are listed and rpoInSeconds of the item of the recovery point is read. A time that
        is missing or cannot be read is left out, never now. A 403 and the deadline are not caught; another failure of the service is kept as two tokens.

    .PARAMETER Context
        The stage context; its DeadlineUtc stops a read before it starts.

    .PARAMETER Request
        VaultId (the id of a Recovery Services vault), JobResourceId (an explicit job id or null), RequestedAt (the request instant or null), RecoveryPointId (Restore.RecoveryPoint.id, whose replicationProtectedItems
        segment names the replicated item), LookbackMinutes (used only when RequestedAt is null), Now (the one clock reading of the run) and Want (job, rpo or both).

    .EXAMPLE
        Get-SiteRecoveryJobTiming -Context $context -Request ([pscustomobject]@{ VaultId = $vaultId; JobResourceId = $null; RequestedAt = $requestedAt; RecoveryPointId = $pointId; LookbackMinutes = 480; Now = $now; Want = @('rpo') })
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Request
    )

    $state = Initialize-ReadState
    $want = Get-CollectorMember -InputObject $Request -Name 'Want'
    $wanted = if ($want -is [System.Collections.IList]) { @($want) } else { @($script:WantJob, $script:WantRpo) }
    $job = @{ Outcome = $script:OutcomeSkipped; Discovery = $script:AbsentToken }
    if ($wanted -ccontains $script:WantJob) { $job = Read-SiteRecoveryJob -Context $Context -State $state -Request $Request }
    $rpo = $null
    if ($wanted -ccontains $script:WantRpo) {
        $vault = Get-ShapedId -Id (Get-CollectorMember -InputObject $Request -Name 'VaultId') -Kind $script:KindRecoveryServices
        $rpo = Read-ReplicationRpo -Context $Context -State $state -Vault $vault -RecoveryPointId (Get-CollectorMember -InputObject $Request -Name 'RecoveryPointId')
    }
    ConvertTo-JobObservation @job -State $state -Rpo $rpo
}

function Get-CollectorNow {
    # The one reading of the clock of this library: a test replaces it, so that nothing else reads a clock and a time that is missing is never made from one.
    [CmdletBinding()]
    [OutputType([datetimeoffset])]
    param()

    [datetimeoffset]::UtcNow
}

function Test-WholeInRange {
    # True when a number is a whole number inside the range, both ends included.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][int[]]$Range)

    $null -ne $Value -and $Value -ge $Range[0] -and $Value -le $Range[1] -and $Value -eq [math]::Floor($Value)
}

function Get-CollectorOption {
    # The options of a collector, each read with a literal key (never a computed key, never passed on whole): jobResourceId (a text of at most 512 characters; an empty text is no id), lookbackMinutes (a whole
    # number of 1 to 1440; default 480) and timeoutMinutes (a whole number of 1 to 240, checked and not used: the orchestrator turns it into the deadline). Problem names the first option that cannot be used.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Option)

    $problem = $null
    $jobId = $null
    if ($Option.ContainsKey('jobResourceId') -and $null -ne $Option['jobResourceId']) {
        $value = $Option['jobResourceId']
        if ($value -isnot [string] -or $value.Length -gt $script:MaxJobResourceIdLength) { $problem = 'jobResourceId' }
        elseif ($value.Length -gt 0) { $jobId = $value }
    }
    $lookback = $script:DefaultLookbackMinutes
    if ($Option.ContainsKey('lookbackMinutes')) {
        $number = ConvertTo-ScanDouble -Value $Option['lookbackMinutes']
        if (Test-WholeInRange -Value $number -Range $script:LookbackMinutesRange) { $lookback = $number }
        elseif ($null -eq $problem) { $problem = 'lookbackMinutes' }
    }
    if ($Option.ContainsKey('timeoutMinutes') -and $null -eq $problem -and -not (Test-WholeInRange -Value (ConvertTo-ScanDouble -Value $Option['timeoutMinutes']) -Range $script:TimeoutMinutesRange)) { $problem = 'timeoutMinutes' }
    [pscustomobject]@{ Problem = $problem; JobResourceId = $jobId; LookbackMinutes = $lookback }
}

function Get-CollectorPreflight {
    # The one prerequisite row of a collector: its options can be used. It names an option, never a value, and a run that only asks for the row makes no call and writes nothing.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Parsed)

    $ok = $null -eq $Parsed.Problem
    $row = [ordered]@{
        id      = $script:ReasonCustomerConfig
        ok      = $ok
        kind    = $script:ReasonCustomerConfig
        message = $(if ($ok) { 'The options can be used.' } else { "The option $($Parsed.Problem) cannot be used." })
    }
    if (-not $ok) { $row['remediation'] = 'Give the option a value inside the range that the descriptor declares, or remove it.' }
    [pscustomobject]$row
}

function Get-RestoreFact {
    # What a collector reads out of Context.Restore, defensively: every member may be absent or null and a timing may be text or a date of three kinds. The request instant and the three instants that the
    # provider result may carry, the id of the recovery point and whether the point says that Site Recovery holds it.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Restore)

    $timing = Get-CollectorMember -InputObject $Restore -Name 'Timings'
    $point = Get-CollectorMember -InputObject $Restore -Name 'RecoveryPoint'
    $id = Get-CollectorMember -InputObject $point -Name 'id'
    $source = Get-CollectorMember -InputObject $point -Name 'source'
    [pscustomobject][ordered]@{
        RequestedAt     = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $timing -Name $script:TimingMember.Requested)
        JobStartedAt    = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $timing -Name $script:TimingMember.JobStarted)
        JobCompletedAt  = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $timing -Name $script:TimingMember.JobCompleted)
        PointCreatedAt  = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $point -Name 'createdAt')
        RecoveryPointId = $(if ($id -is [string] -and $id.Length -gt 0) { $id } else { $null })
        SiteRecovery    = ($source -is [string] -and [string]::Equals($source, $script:SiteRecoverySource, [System.StringComparison]::Ordinal))
    }
}

function Test-NoPlatformProvider {
    # True when Restore.Provider is an object whose kind is oss or partner (compared exactly): such a provider has no platform job. A provider that is a text or null says nothing.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Restore)

    $kind = Get-CollectorMember -InputObject (Get-CollectorMember -InputObject $Restore -Name 'Provider') -Name 'kind'
    if ($kind -isnot [string]) { return $false }
    foreach ($word in $script:NoPlatformProviderKind) { if ([string]::Equals($kind, $word, [System.StringComparison]::Ordinal)) { return $true } }
    $false
}

function Get-VaultPrefix {
    # The id of the vault inside a longer resource id, or $null.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Id)

    $part = ConvertTo-ArmIdPart -Id $Id
    if ($null -eq $part) { return $null }
    $part.VaultId
}

function Get-JobIdKind {
    # What an explicit job id is, from its whole segments: backup (a backupJobs id of a Recovery Services vault), siterecovery (a replicationJobs id of one) or dataprotection (a backupJobs id of a Backup vault);
    # $null for any other id.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Id)

    if ($null -ne (Get-ShapedId -Id $Id -Kind $script:KindRecoveryServices -Shape $script:IdShape.backupJob)) { return $script:PathBackup }
    if ($null -ne (Get-ShapedId -Id $Id -Kind $script:KindRecoveryServices -Shape $script:IdShape.replicationJob)) { return $script:PathSiteRecovery }
    if ($null -ne (Get-ShapedId -Id $Id -Kind $script:KindBackupVault -Shape $script:IdShape.backupJob)) { return $script:PathDataProtection }
    $null
}

function Resolve-CollectorVault {
    # The vault of a run and how it was found. In order: restoredRefs[].sourceVaultId (the distinct values compared ignoring letter case: one is used, two different ones are a conflict), the vault of an
    # explicit job id, the vault of the recovery point id. An explicit job id is read as itself, so it decides the kind and the path, and when its vault kind differs from the kind of another source that has one the
    # sources contradict each other (a conflict). Without an explicit job a Recovery Services vault is on the Site Recovery path when the recovery point says so and on the Backup path otherwise.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Restore, [AllowNull()][object]$JobResourceId, [Parameter(Mandatory)][bool]$SiteRecovery)

    $ignore = [System.StringComparison]::OrdinalIgnoreCase
    $ref = [System.Collections.Generic.List[string]]::new()
    foreach ($item in (Get-CollectorMember -InputObject $Restore -Name 'RestoredRefs')) {
        $id = Get-CollectorMember -InputObject $item -Name 'sourceVaultId'
        if ($id -isnot [string] -or $id.Length -eq 0) { continue }
        $known = $false
        foreach ($other in $ref) { if ([string]::Equals($other, $id, $ignore)) { $known = $true } }
        if (-not $known) { $ref.Add($id) }
    }
    $source = @(
        @{ Name = $script:VaultSourceRefs; Id = $(if ($ref.Count -eq 1) { $ref[0] } else { $null }) }
        @{ Name = $script:VaultSourceJob; Id = $JobResourceId }
        @{ Name = $script:VaultSourcePoint; Id = (Get-CollectorMember -InputObject (Get-CollectorMember -InputObject $Restore -Name 'RecoveryPoint') -Name 'id') }
    )
    $chosen = $null
    foreach ($item in $source) { if ($null -eq $chosen -and $item.Id -is [string] -and $item.Id.Length -gt 0) { $chosen = $item } }
    $vaultId = $null
    $kind = $script:KindNone
    $name = $script:KindNone
    if ($null -ne $chosen) {
        $vaultId = Get-VaultPrefix -Id $chosen.Id
        $kind = Get-VaultKind -VaultId $chosen.Id
        $name = $chosen.Name
    }
    $conflict = $ref.Count -gt 1
    $path = $null
    if ($null -ne $JobResourceId) {
        $kind = Get-VaultKind -VaultId $JobResourceId
        $path = Get-JobIdKind -Id $JobResourceId
        foreach ($item in $source) {
            $other = Get-VaultKind -VaultId $item.Id
            $comparable = $item.Name -cne $script:VaultSourceJob -and $other -cne $script:KindNone -and $kind -cne $script:KindNone
            if ($comparable -and $other -cne $kind) { $conflict = $true }
        }
    }
    elseif ($kind -ceq $script:KindRecoveryServices) { $path = $(if ($SiteRecovery) { $script:PathSiteRecovery } else { $script:PathBackup }) }
    elseif ($kind -ceq $script:KindBackupVault) { $path = $script:PathDataProtection }
    [pscustomobject][ordered]@{ VaultId = $vaultId; Kind = $kind; Source = $name; Path = $path; Conflict = $conflict }
}

function ConvertTo-CollectorMeasurement {
    # One measurement with the unit that the registry gives its name (a name that is not in the table of this library has none and is refused by New-StageMeasurement).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][object]$Value,
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][datetimeoffset]$ObservedAt
    )

    New-StageMeasurement -Name $Name -Value $Value -Unit $script:ClockUnit[$Name] -Source $Source -ObservedAt $ObservedAt
}

function Get-ForgeTimerMeasurements {
    <#
    .SYNOPSIS
        restore.requested and restore.data.ready, copied from Context.Restore.Timings as measurements of the source forge-timer.

    .DESCRIPTION
        Each timer is written when its key (requestedAt, dataReadyAt) holds an instant that MeasuredRecovery would accept, and its observedAt is that instant: it is a clock that Forge took when the event happened. An absent,
        null or unreadable key gives no measurement and nothing here reads a clock to make one.

    .PARAMETER Restore
        Context.Restore (an object or a dictionary; null is allowed).

    .EXAMPLE
        Get-ForgeTimerMeasurements -Restore $context.Restore
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is fixed by the callers of the library')]
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Restore)

    $timing = Get-CollectorMember -InputObject $Restore -Name 'Timings'
    $measurement = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $script:TimerMember.Keys) {
        $instant = ConvertTo-UtcInstant -Value (Get-CollectorMember -InputObject $timing -Name $script:TimerMember[$name])
        if ($null -ne $instant) { $measurement.Add((ConvertTo-CollectorMeasurement -Name $name -Value $instant -Source $script:SourceForgeTimer -ObservedAt $instant)) }
    }
    $measurement.ToArray()
}

function Get-JobMeasurement {
    # The platform measurements of a found job: restore.job.started, restore.job.completed and restore.job.duration, each only when the job gave it; observedAt is the one clock reading of the run.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Observation, [Parameter(Mandatory)][datetimeoffset]$ObservedAt)

    $value = [ordered]@{
        ($script:ClockName.JobStarted)   = $Observation.StartedAt
        ($script:ClockName.JobCompleted) = $Observation.CompletedAt
        ($script:ClockName.JobDuration)  = $Observation.DurationSeconds
    }
    $measurement = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $value.Keys) {
        if ($null -ne $value[$name]) { $measurement.Add((ConvertTo-CollectorMeasurement -Name $name -Value $value[$name] -Source $script:SourcePlatform -ObservedAt $ObservedAt)) }
    }
    , $measurement.ToArray()
}

function Get-AgeMeasurement {
    # restore.recoverypoint.age: the start minus the platform recovery point time, in seconds with 3 decimals. The start is the request instant when it is known (the age is then a Forge timer measurement,
    # because one end of the subtraction is a timer of Forge), else the start of the platform job (the platform's own record), else there is no age; a start before the recovery point writes none either.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Created,
        [AllowNull()][object]$RequestedAt,
        [AllowNull()][object]$JobStartedAt,
        [Parameter(Mandatory)][datetimeoffset]$ObservedAt
    )

    if ($null -eq $Created) { return $null }
    if ($null -ne $RequestedAt) {
        $start = $RequestedAt
        $source = $script:AgeSourceTable[$script:AgeStartRequest]
    }
    elseif ($null -ne $JobStartedAt) {
        $start = $JobStartedAt
        $source = $script:AgeSourceTable[$script:AgeStartJob]
    }
    else { return $null }
    $seconds = [math]::Round(($start - $Created).TotalSeconds, $script:SecondsDecimals)
    if ($seconds -lt 0) { return $null }
    ConvertTo-CollectorMeasurement -Name $script:ClockName.PointAge -Value $seconds -Source $source -ObservedAt $ObservedAt
}

function Initialize-CollectorPlan {
    # What one run builds up before it becomes a result: the coverage state and reason, the fields that count (name to known or not), the measurements, the findings, the sources (api-versions) that were used,
    # whether an evidence file is written, and the members of that file with their empty values.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$ModuleId)

    @{
        ModuleId      = $ModuleId
        State         = $script:CoverageComplete
        Reason        = $null
        Known         = [ordered]@{}
        Measurement   = [System.Collections.Generic.List[object]]::new()
        Finding       = [System.Collections.Generic.List[object]]::new()
        Source        = [System.Collections.Generic.List[string]]::new()
        WriteEvidence = $false
        Evidence      = [ordered]@{
            schemaVersion         = $script:EvidenceSchemaVersion
            module                = $ModuleId
            vaultKind             = $script:KindNone
            vaultSource           = $script:KindNone
            apiVersion            = $null
            discovery             = $null
            outcome               = $null
            pages                 = 0
            jobsSeen              = 0
            candidates            = 0
            ambiguousCandidates   = 0
            fieldsRead            = [string[]]@()
            consistency           = $null
            tiers                 = [string[]]@()
            durationFormat        = $null
            durationConsistent    = $null
            statusWord            = $null
            gaps                  = [string[]]@()
            failure               = $null
            missingRole           = $null
            jobIdSha256           = $null
            recoveryPointIdSha256 = $null
        }
    }
}

function Merge-JobEvidence {
    # The facts of a job observation in the evidence: how it was found, the counts, the names of the fields that were read, the duration format and its consistency, the status as a token, the gaps, the failure
    # as two tokens and the SHA-256 prefix of the job id. No value that can hold a name.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Evidence, [Parameter(Mandatory)][pscustomobject]$Observation)

    $Evidence['discovery'] = $Observation.Discovery
    $Evidence['outcome'] = $Observation.Outcome
    $Evidence['pages'] += $Observation.Pages
    $Evidence['jobsSeen'] = $Observation.JobsSeen
    $Evidence['candidates'] = $Observation.Candidates
    $Evidence['ambiguousCandidates'] = $Observation.Ambiguous
    $Evidence['fieldsRead'] = [string[]]@(@($Evidence['fieldsRead']) + @($Observation.FieldsRead) | Select-Object -Unique)
    $Evidence['durationFormat'] = $Observation.DurationFormat
    $Evidence['durationConsistent'] = $Observation.DurationConsistent
    $Evidence['statusWord'] = $Observation.StatusToken
    $Evidence['gaps'] = [string[]]@(@($Evidence['gaps']) + @($Observation.Gaps) | Select-Object -Unique)
    if ($null -ne $Observation.Failure) { $Evidence['failure'] = $Observation.Failure }
    if ($null -ne $Observation.JobIdSha256) { $Evidence['jobIdSha256'] = $Observation.JobIdSha256 }
}

function Merge-PointEvidence {
    # The facts of a recovery point observation in the evidence: the consistency word, the tier words, the names of the fields that were read, the pages, the gaps and the failure.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Evidence, [Parameter(Mandatory)][pscustomobject]$Observation)

    if ($Observation.Found) {
        $Evidence['consistency'] = $Observation.Consistency
        $Evidence['tiers'] = [string[]]@($Observation.Tier)
    }
    $Evidence['pages'] += $Observation.Pages
    $Evidence['fieldsRead'] = [string[]]@(@($Evidence['fieldsRead']) + @($Observation.FieldsRead) | Select-Object -Unique)
    $Evidence['gaps'] = [string[]]@(@($Evidence['gaps']) + @($Observation.Gaps) | Select-Object -Unique)
    if ($null -ne $Observation.Failure) { $Evidence['failure'] = $Observation.Failure }
}

function Write-CollectorEvidence {
    # The evidence of a run as <module-id>.evidence.json inside the artifacts folder: a temporary file in that folder, moved into place. A file whose resolved path is not directly inside the folder is refused and
    # nothing is written. Returns the file name, or $null when the file was refused.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$ModuleId,
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Evidence
    )

    $folder = [System.IO.Path]::GetFullPath($Directory)
    $name = $ModuleId + $script:EvidenceFileSuffix
    $target = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($folder, $name))
    $inside = [System.IO.Path]::GetDirectoryName($target)
    $trimmed = $folder.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    if (-not [string]::Equals($inside, $trimmed, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    [void][System.IO.Directory]::CreateDirectory($folder)
    $temp = [System.IO.Path]::Combine($folder, ($name + '.' + [guid]::NewGuid().ToString('N') + '.tmp'))
    try {
        [System.IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Evidence -Depth 5), [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::Move($temp, $target, $true)
    }
    finally {
        if ([System.IO.File]::Exists($temp)) { [System.IO.File]::Delete($temp) }
    }
    $name
}

function Get-NotFoundReason {
    # The reason for a search that found nothing: engine-error when the first read failed with a status other than 404, else job-not-found.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Failure, [Parameter(Mandatory)][int]$Reads)

    if ($null -ne $Failure -and $Reads -eq 0 -and -not [string]::Equals([string]$Failure.StatusCode, $script:NotFoundStatusToken, [System.StringComparison]::Ordinal)) { return $script:ReasonEngineError }
    $script:ReasonJobNotFound
}

function Get-RtoOutcome {
    # What the rto-collector says about a job observation, in the plan: the coverage, the measurements and the findings. The fields that count are jobStartedAt and jobCompletedAt, and each is known when the
    # provider supplied it or the platform job gave it. A job that is found with every field and no gap is complete; a job that is found with less is partial(platform-field-absent); a search that found nothing, an
    # ambiguous search and an id of the wrong shape are unavailable. A failed job adds one finding; a Backup job that was cancelled adds none.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][hashtable]$Plan,
        [Parameter(Mandatory)][pscustomobject]$Observation,
        [Parameter(Mandatory)][pscustomobject]$Fact,
        [Parameter(Mandatory)][datetimeoffset]$Now
    )

    $outcome = $Observation.Outcome
    if ($outcome -cne $script:OutcomeFound) {
        $Plan.State = $script:CoverageUnavailable
        $Plan.Reason = $script:ReasonJobNotFound
        if ($outcome -ceq $script:OutcomeInputFormat) { $Plan.Reason = $script:ReasonInputFormat }
        elseif ($outcome -ceq $script:OutcomeNotFound) { $Plan.Reason = Get-NotFoundReason -Failure $Observation.Failure -Reads $Observation.Reads }
        return
    }
    $field = $script:FieldTable[$script:RtoModuleId]
    $Plan.Known[$field[0]] = ($null -ne $Fact.JobStartedAt) -or ($null -ne $Observation.StartedAt)
    $Plan.Known[$field[1]] = ($null -ne $Fact.JobCompletedAt) -or ($null -ne $Observation.CompletedAt)
    foreach ($item in (Get-JobMeasurement -Observation $Observation -ObservedAt $Now)) { $Plan.Measurement.Add($item) }
    if ($Observation.State -ceq $script:StateFailed) {
        $Plan.Finding.Add(@{
                id          = $Plan.ModuleId + '-' + $script:FindingJobFailedId
                severity    = $script:FindingSeverityHigh
                category    = $script:FindingCategoryRecovery
                title       = $script:FindingJobFailedTitle
                remediation = $script:FindingJobFailedRemediation
            })
    }
    $whole = $Plan.Known.Values -notcontains $false -and @($Observation.Gaps).Count -eq 0 -and $null -eq $Observation.Failure
    $Plan.State = $(if ($whole) { $script:CoverageComplete } else { $script:CoveragePartial })
    if (-not $whole) { $Plan.Reason = $script:ReasonFieldAbsent }
}

function Get-CollectorRequest {
    # The request that the readers take, from what the run knows: the vault, the explicit job id, the request instant, the recovery point id, the lookback, the one clock reading and which reads of a Site
    # Recovery observation are wanted.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Vault,
        [AllowNull()][object]$JobResourceId,
        [Parameter(Mandatory)][pscustomobject]$Fact,
        [Parameter(Mandatory)][pscustomobject]$Parsed,
        [Parameter(Mandatory)][datetimeoffset]$Now,
        [AllowNull()][string[]]$Want = $null
    )

    [pscustomobject][ordered]@{
        VaultId         = $Vault.VaultId
        JobResourceId   = $JobResourceId
        RequestedAt     = $Fact.RequestedAt
        RecoveryPointId = $Fact.RecoveryPointId
        LookbackMinutes = $Parsed.LookbackMinutes
        Now             = $Now
        Want            = $Want
        Kind            = $Vault.Kind
    }
}

function Read-RtoPlatform {
    # The restore job, read with the reader of the path.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][pscustomobject]$Request)

    if ($Path -ceq $script:PathBackup) { return Get-BackupJobTiming -Context $Context -Request $Request }
    if ($Path -ceq $script:PathDataProtection) { return Get-DataProtectionJobTiming -Context $Context -Request $Request }
    Get-SiteRecoveryJobTiming -Context $Context -Request $Request
}

function Read-RpoPlatform {
    # What the rpo-collector reads, by path, and what it makes of it. Backup path: the recovery point by its id and, only when the age has to start at the job (the request instant is unknown), the job. Backup
    # vault path: the job first (its source recovery point has the time and its start is the other start of the age), then the recovery points of the instance when the job gave no time. Site Recovery path: the
    # replicated item's RPO, which is read whenever the path is this one; no read of the time of its recovery point is documented. Returns the platform recovery point time, the RPO, the start of the job, and
    # the reads, the gaps and the failure of all of them.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$Plan,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][pscustomobject]$Request,
        [Parameter(Mandatory)][pscustomobject]$Gap
    )

    $created = $null
    $jobStart = $null
    $rpo = $null
    $found = $false
    $observation = [System.Collections.Generic.List[object]]::new()
    if ($Path -ceq $script:PathSiteRecovery) {
        $sr = Get-SiteRecoveryJobTiming -Context $Context -Request $Request
        $observation.Add($sr)
        $rpo = $sr.RpoSeconds
        $found = $sr.RpoOutcome -ceq $script:OutcomeFound
        Merge-JobEvidence -Evidence $Plan.Evidence -Observation $sr
    }
    elseif ($Gap.RecoveryPointTime) {
        if ($Path -ceq $script:PathDataProtection) {
            $job = Get-DataProtectionJobTiming -Context $Context -Request $Request
            Merge-JobEvidence -Evidence $Plan.Evidence -Observation $job
            $observation.Add($job)
            $created = $job.PointTime
            $jobStart = $job.StartedAt
        }
        if ($null -eq $created) {
            $point = Get-RecoveryPointInfo -Context $Context -Request $Request
            Merge-PointEvidence -Evidence $Plan.Evidence -Observation $point
            $observation.Add($point)
            $created = $point.CreatedAt
            $found = $point.Found
        }
        if ($Path -ceq $script:PathBackup -and $null -ne $created -and $null -eq $Request.RequestedAt) {
            $job = Get-BackupJobTiming -Context $Context -Request $Request
            Merge-JobEvidence -Evidence $Plan.Evidence -Observation $job
            $observation.Add($job)
            $jobStart = $job.StartedAt
        }
    }
    $failure = $null
    $reads = 0
    $gaps = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $observation) {
        $reads += $item.Reads
        foreach ($word in @($item.Gaps)) { $gaps.Add($word) }
        if ($null -ne $item.Failure) { $failure = $item.Failure }
    }
    [pscustomobject][ordered]@{ Found = ($found -or $null -ne $created); Created = $created; Rpo = $rpo; JobStart = $jobStart; Reads = $reads; Gaps = [string[]]$gaps.ToArray(); Failure = $failure }
}

function Get-RpoOutcome {
    # What the rpo-collector says about what it read, in the plan. The fields that count are recoveryPointTime and, on the Site Recovery path, replicationRpo; each is known when the provider supplied it (only the time)
    # or the platform gave it. The measurements are the platform recovery point time, the age (the start minus that time; see Get-AgeMeasurement) and the replication RPO, each only when this run read it. A run
    # that read nothing is unavailable; a run that read something and still lacks a field is partial(platform-field-absent), and so is a read that left a gap or a failure.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][hashtable]$Plan,
        [Parameter(Mandatory)][pscustomobject]$Platform,
        [Parameter(Mandatory)][pscustomobject]$Fact,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][datetimeoffset]$Now
    )

    $field = $script:FieldTable[$script:RpoModuleId]
    $Plan.Known[$field[0]] = ($null -ne $Fact.PointCreatedAt) -or ($null -ne $Platform.Created)
    if ($Path -ceq $script:PathSiteRecovery) { $Plan.Known[$script:ReplicationField] = $null -ne $Platform.Rpo }
    if ($null -ne $Platform.Created) { $Plan.Measurement.Add((ConvertTo-CollectorMeasurement -Name $script:ClockName.PointCreated -Value $Platform.Created -Source $script:SourcePlatform -ObservedAt $Now)) }
    $age = Get-AgeMeasurement -Created $Platform.Created -RequestedAt $Fact.RequestedAt -JobStartedAt $Platform.JobStart -ObservedAt $Now
    if ($null -ne $age) { $Plan.Measurement.Add($age) }
    if ($null -ne $Platform.Rpo) { $Plan.Measurement.Add((ConvertTo-CollectorMeasurement -Name $script:ClockName.ReplicationRpo -Value $Platform.Rpo -Source $script:SourcePlatform -ObservedAt $Now)) }
    if ($null -eq $Platform.Created -and $null -eq $Platform.Rpo -and -not $Platform.Found) {
        $Plan.State = $script:CoverageUnavailable
        $Plan.Reason = Get-NotFoundReason -Failure $Platform.Failure -Reads $Platform.Reads
        return
    }
    $whole = $Plan.Known.Values -notcontains $false -and @($Platform.Gaps).Count -eq 0 -and $null -eq $Platform.Failure
    $Plan.State = $(if ($whole) { $script:CoverageComplete } else { $script:CoveragePartial })
    if (-not $whole) { $Plan.Reason = $script:ReasonFieldAbsent }
}

function Complete-CollectorRun {
    # The result of a run: the evidence file when the plan asks for one and the context names a folder, the coverage with its scope (the fields that count, known and not), and the one result that
    # New-StageModuleResult checks. A module writes only the names of its own list (the other module's names are dropped, as a defense), and a module knows neither its mode nor whether it is required.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Plan, [Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][datetimeoffset]$Started)

    $artifact = $null
    $directory = Get-CollectorMember -InputObject $Context -Name 'ArtifactsDir'
    if ($Plan.WriteEvidence -and $directory -is [string] -and $directory.Length -gt 0) { $artifact = Write-CollectorEvidence -Directory $directory -ModuleId $Plan.ModuleId -Evidence $Plan.Evidence }
    $completed = Get-CollectorNow
    if ($completed -lt $Started) { $completed = $Started }
    $own = $script:ModuleMeasurement[$Plan.ModuleId]
    $argument = @{
        Stage         = $script:ResultStage
        ModuleId      = $Plan.ModuleId
        ModuleVersion = $script:ResultVersion
        ModuleClass   = $script:ResultClass
        Maturity      = $script:ResultMaturity
        StartedAt     = $Started.UtcDateTime
        CompletedAt   = $completed.UtcDateTime
        CoverageState = $Plan.State
        Finding       = $Plan.Finding.ToArray()
        Measurement   = @($Plan.Measurement.ToArray() | Where-Object { $own -ccontains $_.name })
    }
    if ($null -ne $Plan.Reason) { $argument['Reason'] = $Plan.Reason }
    if ($Plan.State -ceq $script:CoverageComplete -or $Plan.State -ceq $script:CoveragePartial) {
        $total = $Plan.Known.Count
        $inspected = @($Plan.Known.Values | Where-Object { $_ }).Count
        $argument['Scope'] = @{ unit = $script:ScopeUnit; total = $total; inspected = $inspected; skipped = ($total - $inspected); timedOut = 0; failed = 0 }
    }
    if ($null -ne $artifact) { $argument['ArtifactPath'] = $artifact }
    if ($Plan.Source.Count -gt 0) { $argument['Source'] = [string[]]$Plan.Source.ToArray() }
    New-StageModuleResult @argument
}

function Invoke-CollectorPlatform {
    # The reads of one run and what they make of the plan, with the two failures that are a result and not an exception: a 403 is unavailable(role) and names the missing built-in role, and the deadline is
    # unavailable(timeout). Any other exception goes up.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][hashtable]$Plan,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Vault,
        [Parameter(Mandatory)][pscustomobject]$Fact,
        [Parameter(Mandatory)][pscustomobject]$Parsed,
        [Parameter(Mandatory)][pscustomobject]$Gap,
        [Parameter(Mandatory)][datetimeoffset]$Now
    )

    $path = $Vault.Path
    $isRto = $Plan.ModuleId -ceq $script:RtoModuleId
    $want = $(if ($isRto) { [string[]]@($script:WantJob) } else { [string[]]@($script:WantRpo) })
    $request = Get-CollectorRequest -Vault $Vault -JobResourceId $Parsed.JobResourceId -Fact $Fact -Parsed $Parsed -Now $Now -Want $want
    $Plan.Evidence['apiVersion'] = $script:PathApiVersion[$path]
    $Plan.Source.Add(('{0}@{1}' -f $script:PathNamespace[$path], $script:PathApiVersion[$path]))
    try {
        if ($isRto) {
            $observation = Read-RtoPlatform -Context $Context -Path $path -Request $request
            Merge-JobEvidence -Evidence $Plan.Evidence -Observation $observation
            Get-RtoOutcome -Plan $Plan -Observation $observation -Fact $Fact -Now $Now
        }
        else {
            if ($path -ceq $script:PathSiteRecovery -or $Gap.RecoveryPointTime) {
                $platform = Read-RpoPlatform -Context $Context -Plan $Plan -Path $path -Request $request -Gap $Gap
                Get-RpoOutcome -Plan $Plan -Platform $platform -Fact $Fact -Path $path -Now $Now
            }
            else { foreach ($name in $script:FieldTable[$Plan.ModuleId]) { $Plan.Known[$name] = $true } }
        }
    }
    catch {
        $failure = $_.Exception
        if ($failure -is [ScanAzRestFailed] -and $failure.StatusCode -eq $script:ForbiddenStatus) {
            $role = $script:RoleName[$path]
            $Plan.State = $script:CoverageUnavailable
            $Plan.Reason = $script:ReasonRole
            $Plan.Evidence['missingRole'] = $role
            $Plan.Finding.Add(@{
                    id          = $Plan.ModuleId + '-' + $script:FindingRoleMissingId
                    severity    = $script:FindingSeverityInfo
                    category    = $script:FindingCategoryConfiguration
                    title       = "The built-in role $role is missing at the scope of the vault."
                    remediation = $script:FindingRoleMissingRemediation
                })
        }
        elseif ($failure -is [ScanDeadlineExceeded]) {
            $Plan.State = $script:CoverageUnavailable
            $Plan.Reason = $script:ReasonTimeout
        }
        else { throw }
    }
}

function Invoke-CollectorRun {
    # The whole run of one collector. In order: the options (unavailable(customer-config) when one cannot be used), -Preflight (the one row, no call, nothing written), the provider kind (an open-source or partner
    # provider is not-applicable(no-platform-job) before anything else), the provider-first check (when the provider result already carries what this module reads it makes no call and writes nothing), the timers of
    # the rto-collector, the vault (conflicting sources and a job id of no known shape are unavailable(input-format), no vault is unavailable(job-not-found), another kind of vault is not-applicable) and the reads.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ModuleId,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$Option,
        [switch]$Preflight
    )

    $parsed = Get-CollectorOption -Option $Option
    if ($Preflight) { return Get-CollectorPreflight -Parsed $parsed }
    $started = Get-CollectorNow
    $plan = Initialize-CollectorPlan -ModuleId $ModuleId
    $restore = Get-CollectorMember -InputObject $Context -Name 'Restore'
    if ($null -ne $parsed.Problem) {
        $plan.State = $script:CoverageUnavailable
        $plan.Reason = $script:ReasonCustomerConfig
        return Complete-CollectorRun -Plan $plan -Context $Context -Started $started
    }
    if (Test-NoPlatformProvider -Restore $restore) {
        $plan.State = $script:CoverageNotApplicable
        $plan.Reason = $script:ReasonNoPlatformJob
        return Complete-CollectorRun -Plan $plan -Context $Context -Started $started
    }
    $gap = Get-ProviderTimingGap -Restore $restore
    $fact = Get-RestoreFact -Restore $restore
    $isRto = $ModuleId -ceq $script:RtoModuleId
    $needed = $(if ($isRto) { $gap.JobClock } else { $gap.RecoveryPointTime -or $gap.ReplicationRpo })
    if (-not $needed) {
        foreach ($name in $script:FieldTable[$ModuleId]) { $plan.Known[$name] = $true }
        return Complete-CollectorRun -Plan $plan -Context $Context -Started $started
    }

    $plan.WriteEvidence = $true
    if ($isRto) { foreach ($timer in (Get-ForgeTimerMeasurements -Restore $restore)) { $plan.Measurement.Add($timer) } }
    $vault = Resolve-CollectorVault -Restore $restore -JobResourceId $parsed.JobResourceId -SiteRecovery $fact.SiteRecovery
    $plan.Evidence['vaultKind'] = $vault.Kind
    $plan.Evidence['vaultSource'] = $vault.Source
    if ($null -ne $fact.RecoveryPointId) { $plan.Evidence['recoveryPointIdSha256'] = Get-Sha256Prefix -Text $fact.RecoveryPointId }
    $badJob = $null -ne $parsed.JobResourceId -and $null -eq $vault.Path
    if ($vault.Conflict -or $badJob) {
        $plan.State = $script:CoverageUnavailable
        $plan.Reason = $script:ReasonInputFormat
    }
    elseif ($vault.Kind -ceq $script:KindNone) {
        $plan.State = $script:CoverageUnavailable
        $plan.Reason = $script:ReasonJobNotFound
    }
    elseif ($vault.Kind -ceq $script:KindOther) {
        $plan.State = $script:CoverageNotApplicable
        $plan.Reason = $script:ReasonNoPlatformJob
    }
    else { Invoke-CollectorPlatform -Plan $plan -Context $Context -Vault $vault -Fact $fact -Parsed $parsed -Gap $gap -Now $started }
    Complete-CollectorRun -Plan $plan -Context $Context -Started $started
}

function Invoke-RtoCollector {
    <#
    .SYNOPSIS
        The whole run of the module rto-collector: the platform times of a restore.

    .DESCRIPTION
        Returns one stage-module result for the stage score. When the provider result already carries both job timings it makes no call, adds no measurement and is complete (scope unit field). Otherwise it writes the
        Forge timers restore.requested and restore.data.ready (source forge-timer) when Context.Restore.Timings holds them, finds the restore job of the vault and writes restore.job.started,
        restore.job.completed and restore.job.duration (source platform) for what the job gave. GET only, through Invoke-ScanAzRest. -WhatIf is not looked at: the module only reads. -Preflight returns the one
        prerequisite row and makes no call. A 403 is unavailable(role), the deadline is unavailable(timeout).

    .PARAMETER Context
        The stage context of the score stage (Restore, ArtifactsDir, DeadlineUtc).

    .PARAMETER Options
        jobResourceId, lookbackMinutes (default 480) and timeoutMinutes (checked only).

    .PARAMETER Preflight
        Returns the prerequisite row and does nothing else.

    .EXAMPLE
        Invoke-RtoCollector -Context $context -Options @{ lookbackMinutes = 240 }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    Invoke-CollectorRun -ModuleId $script:RtoModuleId -Context $Context -Option $Options -Preflight:$Preflight
}

function Invoke-RpoCollector {
    <#
    .SYNOPSIS
        The whole run of the module rpo-collector: the platform recovery point time, the age and the replication RPO of a restore.

    .DESCRIPTION
        Returns one stage-module result for the stage score. When the provider result already carries the recovery point time and the recovery point is not a Site Recovery one it makes no call and is complete. Otherwise it
        reads the recovery point of the vault by its id (a Backup vault: through its restore job, then the recovery points of its backup instance) and writes restore.recoverypoint.created and
        restore.recoverypoint.age (source platform; forge-timer when the age starts at the request instant), and on the Site Recovery path replication.rpo. GET only, through Invoke-ScanAzRest. -WhatIf is not
        looked at: the module only reads. -Preflight returns the one prerequisite row and makes no call.

    .PARAMETER Context
        The stage context of the score stage (Restore, ArtifactsDir, DeadlineUtc).

    .PARAMETER Options
        jobResourceId, lookbackMinutes (default 480) and timeoutMinutes (checked only).

    .PARAMETER Preflight
        Returns the prerequisite row and does nothing else.

    .EXAMPLE
        Invoke-RpoCollector -Context $context -Options @{}
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    Invoke-CollectorRun -ModuleId $script:RpoModuleId -Context $Context -Option $Options -Preflight:$Preflight
}

Export-ModuleMember -Function Get-VaultKind, Get-ProviderTimingGap, Get-ForgeTimerMeasurements, Get-BackupJobTiming, Get-DataProtectionJobTiming, Get-SiteRecoveryJobTiming, Get-RecoveryPointInfo, Invoke-RtoCollector, Invoke-RpoCollector
