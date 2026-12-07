#Requires -Version 7.4

<#
.SYNOPSIS
    The file and NAS on-ramp of Forge Connect: the right ingest path for a source, and the health of the two ingest services.

.DESCRIPTION
    Get-IngestPathRecommendation answers which Azure service brings a source's files in, from the kind of the source and nothing else:

        a NAS share over SMB or an export over NFS         Azure Storage Mover, with an agent (agentless SMB only with private connectivity and
                                                           credentials held in Azure Key Vault)
        an Amazon S3 bucket                                Azure Storage Mover, cloud to cloud
        a Windows Server volume with the file system NTFS  Azure File Sync (a server endpoint)
        a Windows Server volume that is ReFS or FAT        Azure Storage Mover, over an SMB share of the volume; never File Sync
        a share that speaks SMB 1.x only                   the finding smb1-unsupported and no path
        a source of the kind unknown                       the info finding source-unknown and no path
        Google Cloud Storage and FSx for SMB (preview)     only with the option allowPreviewSources set to true, labelled maturity preview

    Every answer carries the egress-estimate hook (a call to Get-ConnectEgressEstimate) and a mention of Azure Data Box
    for offline seeding, which is text and no module. The function reads nothing and calls nothing.

    Get-StorageMoverIngestResult and Get-FileSyncIngestResult are the readers behind the stage modules storage-mover-ingest and file-sync-ingest. They read
    through Invoke-ScanAzRest with GET only, and return one native stage-module result. The lag of the ingest is reported as the canonical measurement ingest.lag,
    built with New-StageMeasurement (unit s, source platform), and never as a finding.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'ConnectCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

$script:SourceKind = [System.Collections.Generic.HashSet[string]]::new([string[]]@('smb-share', 'nfs-export', 'windows-volume', 's3-bucket', 'gcs-bucket', 'fsx-smb-share', 'unknown'), [System.StringComparer]::Ordinal)
$script:PreviewKind = [System.Collections.Generic.HashSet[string]]::new([string[]]@('gcs-bucket', 'fsx-smb-share'), [System.StringComparer]::Ordinal)
$script:KindProtocol = @{
    'smb-share'     = [string[]]@('smb1', 'smb2', 'smb3')
    'fsx-smb-share' = [string[]]@('smb1', 'smb2', 'smb3')
    'nfs-export'    = [string[]]@('nfs3', 'nfs4')
}
$script:FileSystem = [System.Collections.Generic.HashSet[string]]::new([string[]]@('ntfs', 'refs', 'fat', 'other'), [System.StringComparer]::Ordinal)
$script:KindCloud = @{ 'smb-share' = 'internet'; 'nfs-export' = 'internet'; 'windows-volume' = 'internet'; 's3-bucket' = 'aws'; 'gcs-bucket' = 'gcp'; 'fsx-smb-share' = 'aws'; 'unknown' = 'internet' }
$script:ServiceModule = @{ 'storage-mover' = 'storage-mover-ingest'; 'file-sync' = 'file-sync-ingest' }

$script:Text = @{
    Source        = 'The source is not one that Get-IngestPathRecommendation knows: it needs a kind (smb-share, nfs-export, windows-volume, s3-bucket, gcs-bucket, fsx-smb-share or unknown), a protocol that fits the kind (smb1, smb2 or smb3 for a share, nfs3 or nfs4 for an export, none for the others) and, for a windows-volume only, a fileSystem (ntfs, refs, fat or other).'
    Option        = 'The options are not ones that Get-IngestPathRecommendation knows: only allowPreviewSources, true or false, is read.'
    NasAgent      = 'Azure Storage Mover copies the share with an agent that runs on a host near the source (agent-based).'
    Agentless     = 'Copying an SMB share without an agent host (agentless) works only with private connectivity from Azure to the source and with the credentials held in Azure Key Vault.'
    S3            = 'Azure Storage Mover copies from the bucket to Azure Blob storage in the cloud, with no agent (cloud to cloud).'
    FileSync      = 'Azure File Sync needs a Windows Server with the NTFS volume attached directly: the volume becomes a server endpoint of a sync group.'
    VolumeViaSmb  = 'The volume is not NTFS, so it cannot be a File Sync server endpoint: share it over SMB and copy it with Azure Storage Mover.'
    PreviewSource = 'This source type is in preview.'
    Egress        = "The provider of the source charges for the data that leaves it: estimate that cost with Get-ConnectEgressEstimate and the customer's own rates (data into Azure is not charged)."
    DataBox       = 'For a very large first copy, offline seeding with Azure Data Box is an option; it is a manual step that no module drives.'
}

function Get-IngestErrorRecord {
    # A terminating ErrorRecord whose FullyQualifiedErrorId is ConnectConfigError; the message is fixed text, never an argument.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), 'ConnectConfigError', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function Get-IngestMember {
    # One member of a dictionary or of a custom object by its name, or $null when there is none.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    if ($null -ne $InputObject -and $InputObject -isnot [string] -and $InputObject.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        $property = $InputObject.PSObject.Properties[$Name]
        if ($null -ne $property) { return , $property.Value }
    }
    $null
}

function ConvertTo-IngestSource {
    # The kind, the protocol and the file system of a source, checked against the vocabulary and against each other; ConnectConfigError otherwise.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Source)

    $isObject = $Source -is [System.Collections.IDictionary] -or ($null -ne $Source -and $Source -isnot [string] -and $Source.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject])
    $kind = Get-IngestMember -InputObject $Source -Name 'kind'
    $protocol = Get-IngestMember -InputObject $Source -Name 'protocol'
    $fileSystem = Get-IngestMember -InputObject $Source -Name 'fileSystem'
    if (-not $isObject -or $kind -isnot [string] -or -not $script:SourceKind.Contains($kind)) { throw (Get-IngestErrorRecord -Message $script:Text.Source) }

    $allowedProtocol = [string[]]@(if ($script:KindProtocol.ContainsKey($kind)) { $script:KindProtocol[$kind] })
    if ($null -ne $protocol -and ($protocol -isnot [string] -or [System.Array]::IndexOf($allowedProtocol, $protocol) -lt 0)) { throw (Get-IngestErrorRecord -Message $script:Text.Source) }
    $isVolume = [string]::Equals($kind, 'windows-volume', [System.StringComparison]::Ordinal)
    if ($isVolume -and ($fileSystem -isnot [string] -or -not $script:FileSystem.Contains($fileSystem))) { throw (Get-IngestErrorRecord -Message $script:Text.Source) }
    if (-not $isVolume -and $null -ne $fileSystem) { throw (Get-IngestErrorRecord -Message $script:Text.Source) }
    [pscustomobject]@{ Kind = $kind; Protocol = $protocol; FileSystem = $fileSystem }
}

function ConvertTo-IngestAllowPreview {
    # The one option that the recommendation reads: allowPreviewSources, a boolean. Anything else is ConnectConfigError.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Options)

    if ($null -eq $Options) { return $false }
    if ($Options -isnot [System.Collections.IDictionary]) { throw (Get-IngestErrorRecord -Message $script:Text.Option) }
    $allow = $false
    foreach ($key in $Options.Keys) {
        if ($key -isnot [string] -or -not [string]::Equals($key, 'allowPreviewSources', [System.StringComparison]::Ordinal) -or $Options[$key] -isnot [bool]) { throw (Get-IngestErrorRecord -Message $script:Text.Option) }
        $allow = [bool]$Options[$key]
    }
    $allow
}

function Get-IngestFinding {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('smb1-unsupported', 'preview-source-disabled', 'source-unknown', IgnoreCase = $false)][string]$Id
    )

    if ([string]::Equals($Id, 'source-unknown', [System.StringComparison]::Ordinal)) {
        return [pscustomobject][ordered]@{
            id          = $Id
            severity    = 'info'
            category    = 'configuration'
            title       = 'The kind of the source is not known, so no ingest path is recommended'
            remediation = 'Name the kind of the source (an SMB share, an NFS export, a Windows volume or an S3 bucket) and ask again.'
        }
    }
    if ([string]::Equals($Id, 'smb1-unsupported', [System.StringComparison]::Ordinal)) {
        return [pscustomobject][ordered]@{
            id          = $Id
            severity    = 'high'
            category    = 'configuration'
            title       = 'The source speaks SMB 1.x only, which no recommended ingest path supports'
            remediation = 'Enable SMB 2 or SMB 3 on the source, or move the data to a host that does, and ask again.'
        }
    }
    [pscustomobject][ordered]@{
        id          = $Id
        severity    = 'info'
        category    = 'configuration'
        title       = 'This source type is in preview and allowPreviewSources is not true, so no path is recommended'
        remediation = 'Set options.allowPreviewSources to true to see the preview path.'
    }
}

function Get-IngestPathResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][string]$Service,
        [AllowNull()][string]$Mode,
        [AllowNull()][string]$Maturity,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Note,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Finding,
        [Parameter(Mandatory)][string]$Kind
    )

    $hasPath = -not [string]::IsNullOrEmpty($Service)
    $recommendation = 'none'
    if ($hasPath) { $recommendation = if ([string]::Equals($Service, 'file-sync', [System.StringComparison]::Ordinal)) { 'azure-file-sync' } else { 'azure-storage-mover' } }
    $notes = [System.Collections.Generic.List[string]]::new()
    $notes.AddRange($Note)
    $notes.Add($script:Text.Egress)
    $notes.Add($script:Text.DataBox)
    [pscustomobject][ordered]@{
        recommendation = $recommendation
        service        = $(if ($hasPath) { $Service } else { $null })
        ingestModule   = $(if ($hasPath) { $script:ServiceModule[$Service] } else { $null })
        mode           = $(if ($hasPath) { $Mode } else { $null })
        maturity       = $(if ($hasPath) { $Maturity } else { $null })
        notes          = [string[]]$notes.ToArray()
        findings       = [object[]]@($Finding)
        egressEstimate = [pscustomobject][ordered]@{
            function              = 'Get-ConnectEgressEstimate'
            module                = 'egress-cost-model'
            sourceCloud           = $script:KindCloud[$Kind]
            direction             = 'out'
            customerRatesRequired = $true
        }
    }
}

function Get-IngestPathRecommendation {
    <#
    .SYNOPSIS
        The Azure service that should bring a source's files in, with the notes, the findings and the egress-estimate hook.

    .DESCRIPTION
        See the module help for the table. The answer is { recommendation (azure-storage-mover, azure-file-sync or none), service, ingestModule (the stage
        module that reports the health of that path), mode, maturity, notes[], findings[], egressEstimate }. service, ingestModule, mode and maturity are $null
        when there is no path. A finding has the stage-result members (id, severity, category, title, remediation). An invalid source or option is ConnectConfigError
        with a fixed message that repeats nothing the caller passed.

    .PARAMETER Source
        { kind, protocol?, fileSystem? } (a name or any other member is ignored and never repeated): kind is smb-share, nfs-export, windows-volume, s3-bucket, gcs-bucket,
        fsx-smb-share or unknown; protocol is smb1, smb2 or smb3
        for a share (and for fsx-smb-share) and nfs3 or nfs4 for an export, and is not given for the others; fileSystem (ntfs, refs, fat or other) is required for a
        windows-volume and not given for the others. All words are compared ordinally.

    .PARAMETER Options
        $null, or a dictionary whose only key is allowPreviewSources (a boolean). Google Cloud Storage and FSx for SMB are recommended, with maturity preview,
        only when it is true.

    .EXAMPLE
        Get-IngestPathRecommendation -Source @{ kind = 'windows-volume'; fileSystem = 'ntfs' }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][object]$Source,
        [AllowNull()][AllowEmptyCollection()][AllowEmptyString()][object]$Options = $null
    )

    $parsed = ConvertTo-IngestSource -Source $Source
    $allowPreview = ConvertTo-IngestAllowPreview -Options $Options
    $kind = $parsed.Kind
    $none = @{ Service = $null; Mode = $null; Maturity = $null; Kind = $kind }

    if ([string]::Equals($kind, 'unknown', [System.StringComparison]::Ordinal)) { return Get-IngestPathResult @none -Note @() -Finding @(Get-IngestFinding -Id 'source-unknown') }
    if ($script:PreviewKind.Contains($kind) -and -not $allowPreview) { return Get-IngestPathResult @none -Note @() -Finding @(Get-IngestFinding -Id 'preview-source-disabled') }
    if ([string]::Equals([string]$parsed.Protocol, 'smb1', [System.StringComparison]::Ordinal)) { return Get-IngestPathResult @none -Note @() -Finding @(Get-IngestFinding -Id 'smb1-unsupported') }

    $maturity = if ($script:PreviewKind.Contains($kind)) { 'preview' } else { 'ga' }
    $note = [System.Collections.Generic.List[string]]::new()
    $service = 'storage-mover'
    $mode = 'agent-based'
    switch ($kind) {
        'windows-volume' {
            if ([string]::Equals($parsed.FileSystem, 'ntfs', [System.StringComparison]::Ordinal)) { $service = 'file-sync'; $mode = 'server-endpoint'; $note.Add($script:Text.FileSync) }
            else { $note.Add($script:Text.VolumeViaSmb); $note.Add($script:Text.NasAgent) }
        }
        { $_ -in 's3-bucket', 'gcs-bucket' } { $mode = 'cloud-to-cloud'; $note.Add($script:Text.S3) }
        default { $note.Add($script:Text.NasAgent); if ($kind -in 'smb-share', 'fsx-smb-share') { $note.Add($script:Text.Agentless) } }
    }
    if ([string]::Equals($maturity, 'preview', [System.StringComparison]::Ordinal)) { $note.Add($script:Text.PreviewSource) }
    Get-IngestPathResult -Service $service -Mode $mode -Maturity $maturity -Note $note.ToArray() -Finding @() -Kind $kind
}

$script:IdOptions = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:Guid = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
$script:ResourceIdPattern = @{
    'storage-mover' = '\A/subscriptions/' + $script:Guid + '/resourceGroups/[A-Za-z0-9_.()-]{1,90}/providers/Microsoft\.StorageMover/storageMovers/[A-Za-z0-9_-]{1,64}\z'
    'file-sync'     = '\A/subscriptions/' + $script:Guid + '/resourceGroups/[A-Za-z0-9_.()-]{1,90}/providers/Microsoft\.StorageSync/storageSyncServices/[A-Za-z0-9_.-]{1,50}\z'
}
$script:ChildIdPattern = '\A/subscriptions/' + $script:Guid + '/resourceGroups/[A-Za-z0-9_.()-]{1,90}/providers/Microsoft\.(StorageMover|StorageSync)/[A-Za-z0-9_./-]{1,400}\z'
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:EarliestYear = 2000
$script:MaxPage = 20
$script:MaxItem = 200
$script:MaxCall = 400

# unverified: no page says what any of these words means, and the dev subscription holds no Storage Mover and no Storage Sync item, so every fixture that
# holds them is synthetic. They are the words and member names of the specification repository (Storage Mover 2024-07-01, Storage Sync 2022-09-01), compared
# exactly: a word that is not listed is never read as a sign of health. The one number is the age of a heartbeat after which a registered server counts as offline.
$script:RunSucceeded = 'Succeeded'
$script:RunFailed = 'Failed'
$script:AgentReporting = [System.Collections.Generic.HashSet[string]]::new([string[]]@('Online', 'Executing'), [System.StringComparer]::Ordinal)
$script:SyncHealthy = 'Healthy'
$script:SyncError = 'Error'
$script:HeartbeatSeconds = 3600

$script:Text.Rpo = 'The RPO target is not one that the module reads: it is a whole number from 1 to 99999 followed by m, h or d (for example 4h), or empty.'
$script:Text.ResourceId = 'The resource id is not one of the service that the module reads: it has the form /subscriptions/<id>/resourceGroups/<group>/providers/<provider>/<type>/<name> of that service, or is empty.'
$script:Text.Context = 'The context has no usable SubscriptionId.'

$script:IngestProfile = @{
    'storage-mover' = @{
        ModuleId = 'storage-mover-ingest'
        Source   = 'Microsoft.StorageMover'
        IdOption = 'storageMoverId'
        Health   = @{
            failed = @{ id = 'ingest-job-failed'; severity = 'high'; category = 'availability'; title = 'The latest run of a Storage Mover job definition failed'; remediation = 'Open the job run in Azure Storage Mover, fix the cause and start the job again.' }
        }
        Stale    = @{ id = 'ingest-stale'; severity = 'high'; category = 'recovery'; title = 'The last successful ingest of a job definition is older than the RPO target, or there is none'; remediation = 'Run the job, or fix what keeps it from finishing, so that the ingest meets the RPO target.' }
        Agent    = @{ id = 'ingest-agent-offline'; severity = 'high'; category = 'availability'; title = 'A Storage Mover agent is not reporting'; remediation = 'Check that the agent host is running and can reach Azure, then check the agent in Azure Storage Mover.' }
    }
    'file-sync'     = @{
        ModuleId = 'file-sync-ingest'
        Source   = 'Microsoft.StorageSync'
        IdOption = 'storageSyncServiceId'
        Health   = @{
            error = @{ id = 'sync-unhealthy'; severity = 'high'; category = 'availability'; title = 'A File Sync server endpoint is in error'; remediation = 'Open the server endpoint in Azure File Sync, fix the reported error and wait for the next sync.' }
            other = @{ id = 'sync-unhealthy'; severity = 'medium'; category = 'availability'; title = 'A File Sync server endpoint is not reported healthy'; remediation = 'Open the server endpoint in Azure File Sync and check its sync status.' }
        }
        Stale    = @{ id = 'server-endpoint-stale'; severity = 'high'; category = 'recovery'; title = 'The last successful sync of a server endpoint is older than the RPO target, or there is none'; remediation = 'Fix what keeps the server endpoint from syncing, so that the ingest meets the RPO target.' }
        Agent    = $null
    }
}

function ConvertTo-IngestRpoTarget {
    # The RPO target as seconds, or $null when there is none (an empty text); ConnectConfigError for anything that is not a whole number of 1 to 99999 and m, h or d.
    [CmdletBinding()]
    [OutputType([System.Nullable[long]])]
    param([AllowNull()][AllowEmptyString()][object]$Text)

    if ($null -eq $Text -or ($Text -is [string] -and $Text.Length -eq 0)) { return $null }
    if ($Text -isnot [string] -or $Text -cnotmatch '\A[1-9][0-9]{0,4}[mhd]\z') { throw (Get-IngestErrorRecord -Message $script:Text.Rpo) }
    $count = [long]::Parse($Text.Substring(0, $Text.Length - 1), $script:Invariant)
    $unit = $Text.Substring($Text.Length - 1)
    if ([string]::Equals($unit, 'm', [System.StringComparison]::Ordinal)) { return $count * 60 }
    if ([string]::Equals($unit, 'h', [System.StringComparison]::Ordinal)) { return $count * 3600 }
    $count * 86400
}

function ConvertTo-IngestResourceId {
    # The resource id of the service, or an empty text when none is given (every resource of the subscription); ConnectConfigError for any other value.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Service
    )

    if ($null -eq $Value) { return '' }
    if ($Value -isnot [string]) { throw (Get-IngestErrorRecord -Message $script:Text.ResourceId) }
    if ($Value.Length -eq 0) { return '' }
    if ($Value.Contains('..') -or -not [regex]::IsMatch($Value, $script:ResourceIdPattern[$Service], $script:IdOptions)) { throw (Get-IngestErrorRecord -Message $script:Text.ResourceId) }
    $Value
}

function Test-IngestOption {
    <#
    .SYNOPSIS
        Checks the options of an ingest module that can be checked without Azure: rpoTarget and the resource id option of the service.

    .PARAMETER Service
        storage-mover (option storageMoverId) or file-sync (option storageSyncServiceId).

    .PARAMETER Option
        The options of the module: a dictionary or $null.

    .OUTPUTS
        { Valid, Problem[] }: Problem names the options that are not usable, never their values.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('storage-mover', 'file-sync', IgnoreCase = $false)][string]$Service,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Option
    )

    $problem = [System.Collections.Generic.List[string]]::new()
    try { $null = ConvertTo-IngestRpoTarget -Text (Get-IngestMember -InputObject $Option -Name 'rpoTarget') }
    catch { $problem.Add('rpoTarget') }
    $name = $script:IngestProfile[$Service].IdOption
    try { $null = ConvertTo-IngestResourceId -Value (Get-IngestMember -InputObject $Option -Name $name) -Service $Service }
    catch { $problem.Add($name) }
    [pscustomobject]@{ Valid = ($problem.Count -eq 0); Problem = [string[]]$problem.ToArray() }
}

function ConvertTo-IngestInstant {
    # A timestamp of the service as a UTC [datetime]; $null when it is not a real time with a zone: a time without a zone, a text of another form,
    # a number, and any time before the year 2000 (a service writes the year 1 for never).
    [CmdletBinding()]
    [OutputType([System.Nullable[datetime]])]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Year -lt $script:EarliestYear -or $Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -isnot [string]) { return $null }
    $shaped = [regex]::Replace($Value, '(\.[0-9]{7})[0-9]{1,2}(?=Z\z|[+-][0-9]{2}:[0-9]{2}\z)', '$1')
    if ($shaped -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,7})?(Z|[+-][0-9]{2}:[0-9]{2})\z') { return $null }
    $parsed = [datetimeoffset]::MinValue
    $format = [string[]]@("yyyy-MM-dd'T'HH:mm:ssK", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFK")
    if (-not [datetimeoffset]::TryParseExact($shaped, $format, $script:Invariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $null }
    if ($parsed.Year -lt $script:EarliestYear) { return $null }
    $parsed.UtcDateTime
}

function Get-IngestProperty {
    # One member of the properties of a resource, or $null.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Item,
        [Parameter(Mandatory)][string]$Name
    )

    Get-IngestMember -InputObject (Get-IngestMember -InputObject $Item -Name 'properties') -Name $Name
}

function Get-IngestItemId {
    # The id of a listed item when it is a resource id of the two services (no query string, no dot segment); $null otherwise.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Item)

    $id = Get-IngestMember -InputObject $Item -Name 'id'
    if ($id -is [string] -and -not $id.Contains('..') -and [regex]::IsMatch($id, $script:ChildIdPattern, $script:IdOptions)) { return $id }
    $null
}

function Get-IngestFailureReason {
    # The reason of a coverage for a failed call: role for 401 and 403, timeout for the deadline, not-found for 404, engine-error for the rest.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $id = $ErrorRecord.FullyQualifiedErrorId
    if ([string]::Equals($id, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { return 'timeout' }
    if ([string]::Equals($id, 'ScanAzRestFailed', [System.StringComparison]::Ordinal) -and $ErrorRecord.Exception -is [ScanAzRestFailed]) {
        $status = $ErrorRecord.Exception.StatusCode
        if ($status -eq 401 -or $status -eq 403) { return 'role' }
        if ($status -eq 404) { return 'not-found' }
    }
    'engine-error'
}

function Invoke-IngestGet {
    # One GET through the one Azure door; { Reason, Body } with an empty Reason on success.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][hashtable]$Query
    )

    try {
        $arguments = @{ Context = $Context; Uri = $Uri }
        if ($Query.Count -gt 0) { $arguments['UriParameter'] = $Query }
        [pscustomobject]@{ Reason = ''; Body = (Invoke-ScanAzRest @arguments) }
    }
    catch {
        [pscustomobject]@{ Reason = (Get-IngestFailureReason -ErrorRecord $_); Body = $null }
    }
}

function Get-IngestNextQuery {
    # The continuation parameters of a nextLink (everything but api-version), URL-decoded; $null when the link cannot be followed: not an https address,
    # a parameter that is not name=value with a plain name, or no continuation parameter at all (it would read the first page again).
    [CmdletBinding()]
    param([AllowNull()][string]$Link)

    $address = $null
    if (-not [uri]::TryCreate([string]$Link, [System.UriKind]::Absolute, [ref]$address) -or -not [string]::Equals($address.Scheme, 'https', [System.StringComparison]::Ordinal)) { return $null }
    $query = @{}
    foreach ($pair in $address.Query.TrimStart('?').Split('&', [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $separator = $pair.IndexOf('=')
        if ($separator -lt 1) { return $null }
        $name = [uri]::UnescapeDataString($pair.Substring(0, $separator))
        $value = [uri]::UnescapeDataString($pair.Substring($separator + 1))
        if ($name -cnotmatch '\A[$A-Za-z0-9_.-]{1,64}\z' -or $value.Length -gt 2000) { return $null }
        if (-not [string]::Equals($name, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) { $query[$name] = $value }
    }
    if ($query.Count -eq 0) { return $null }
    $query
}

function Get-IngestPage {
    # Every item of one list, following nextLink for at most 20 pages and 200 items and at most the calls that Budget has left:
    # { Reason, Item[], Truncated }; Truncated is true when one of those limits left something unread. A 404 on a list of children is an empty list.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Api,
        [Parameter(Mandatory)][pscustomobject]$Budget
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $query = @{}
    $page = 0
    while ($true) {
        if ($page -ge $script:MaxPage -or $Budget.Remaining -le 0) { return [pscustomobject]@{ Reason = ''; Item = $items.ToArray(); Truncated = $true } }
        $page++
        $Budget.Remaining--
        $answer = Invoke-IngestGet -Context $Context -Uri "${Path}?api-version=$Api" -Query $query
        if ([string]::Equals($answer.Reason, 'not-found', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Reason = ''; Item = $items.ToArray(); Truncated = $false } }
        if ($answer.Reason.Length -gt 0) { return [pscustomobject]@{ Reason = $answer.Reason; Item = $items.ToArray(); Truncated = $false } }
        $value = Get-IngestMember -InputObject $answer.Body -Name 'value'
        $dropped = $false
        foreach ($entry in @($value)) {
            if ($null -eq $entry) { continue }
            if ($items.Count -lt $script:MaxItem) { $items.Add($entry) } else { $dropped = $true }
        }
        $link = Get-IngestMember -InputObject $answer.Body -Name 'nextLink'
        $hasNext = $link -is [string] -and $link.Length -gt 0
        if ($dropped -or ($hasNext -and $items.Count -ge $script:MaxItem)) { return [pscustomobject]@{ Reason = ''; Item = $items.ToArray(); Truncated = $true } }
        if (-not $hasNext) { return [pscustomobject]@{ Reason = ''; Item = $items.ToArray(); Truncated = $false } }
        $query = Get-IngestNextQuery -Link $link
        if ($null -eq $query) { return [pscustomobject]@{ Reason = 'engine-error'; Item = $items.ToArray(); Truncated = $false } }
    }
}

function Test-IngestStop {
    # Records in the state what a page said (it was cut short, or it failed); true when the read must stop because it failed.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][pscustomobject]$Page
    )

    if ($Page.Truncated) { $State.Truncated = $true }
    if ($Page.Reason.Length -eq 0) { return $false }
    $State.Reason = $Page.Reason
    $true
}

function Get-IngestRoot {
    # The services to read: the one that the option names (after a GET of it: a 404 is customer-config) or every one of the subscription.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [Parameter(Mandatory)][string]$Subscription,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ResourceId,
        [Parameter(Mandatory)][pscustomobject]$Budget,
        [Parameter(Mandatory)][string]$Api,
        [Parameter(Mandatory)][string]$Collection
    )

    $root = [pscustomobject]@{ Reason = ''; Id = [string[]]@(); Truncated = $false }
    if ($ResourceId.Length -gt 0) {
        $Budget.Remaining--
        $probe = Invoke-IngestGet -Context $Context -Uri "${ResourceId}?api-version=$Api" -Query @{}
        if ($probe.Reason.Length -gt 0) {
            $root.Reason = if ([string]::Equals($probe.Reason, 'not-found', [System.StringComparison]::Ordinal)) { 'customer-config' } else { $probe.Reason }
            return $root
        }
        $root.Id = [string[]]@($ResourceId)
        return $root
    }
    $page = Get-IngestPage -Context $Context -Path "/subscriptions/$Subscription/providers/$Collection" -Api $Api -Budget $Budget
    $root.Reason = $page.Reason
    $root.Truncated = $page.Truncated
    $root.Id = [string[]]@($page.Item | ForEach-Object { Get-IngestItemId -Item $_ } | Where-Object { $null -ne $_ })
    $root
}

function Get-StorageMoverUnit {
    # One job definition as { Ref, Health, LastSuccess }: failed when its latest run (by start time) has the status Failed, and the last success is the
    # greatest usable end time of a run with the status Succeeded.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Ref,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Run
    )

    $lastSuccess = $null
    $latestStart = $null
    $latestStatus = ''
    foreach ($entry in $Run) {
        $status = Get-IngestProperty -Item $entry -Name 'status'
        $start = ConvertTo-IngestInstant -Value (Get-IngestProperty -Item $entry -Name 'executionStartTime')
        $end = ConvertTo-IngestInstant -Value (Get-IngestProperty -Item $entry -Name 'executionEndTime')
        $isSuccess = $status -is [string] -and [string]::Equals($status, $script:RunSucceeded, [System.StringComparison]::Ordinal)
        if ($isSuccess -and $null -ne $end -and ($null -eq $lastSuccess -or $end -gt $lastSuccess)) { $lastSuccess = $end }
        if ($null -ne $start -and ($null -eq $latestStart -or $start -gt $latestStart)) {
            $latestStart = $start
            $latestStatus = if ($status -is [string]) { $status } else { '' }
        }
    }
    $health = if ([string]::Equals($latestStatus, $script:RunFailed, [System.StringComparison]::Ordinal)) { 'failed' } else { '' }
    [pscustomobject]@{ Ref = $Ref; Health = $health; LastSuccess = $lastSuccess }
}

function Read-StorageMoverState {
    # Reads the Storage Movers, their agents and the runs of every job definition: { Reason, Unit[], Agent[], Truncated }. Reason is set when a call failed.
    # A job definition whose runs a limit cut short is not evaluated (it would be reported stale for runs that were never read); once the calls are
    # used up nothing more is read.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [Parameter(Mandatory)][string]$Subscription,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ResourceId,
        [Parameter(Mandatory)][pscustomobject]$Budget
    )

    $api = Get-ConnectApiVersion -Service 'storagemover'
    $state = [pscustomobject]@{ Reason = ''; Unit = [System.Collections.Generic.List[object]]::new(); Agent = [System.Collections.Generic.List[object]]::new(); Truncated = $false }
    $root = Get-IngestRoot -Context $Context -Subscription $Subscription -ResourceId $ResourceId -Budget $Budget -Api $api -Collection 'Microsoft.StorageMover/storageMovers'
    if (Test-IngestStop -State $state -Page ([pscustomobject]@{ Reason = $root.Reason; Truncated = $root.Truncated })) { return $state }
    foreach ($moverPath in $root.Id) {
        $agents = Get-IngestPage -Context $Context -Path "$moverPath/agents" -Api $api -Budget $Budget
        if (Test-IngestStop -State $state -Page $agents) { return $state }
        foreach ($agent in $agents.Item) {
            $agentId = Get-IngestItemId -Item $agent
            if ($null -eq $agentId) { continue }
            $status = Get-IngestProperty -Item $agent -Name 'agentStatus'
            $state.Agent.Add([pscustomobject]@{ Ref = $agentId; Reporting = ($status -is [string] -and $script:AgentReporting.Contains($status)) })
        }
        $projects = Get-IngestPage -Context $Context -Path "$moverPath/projects" -Api $api -Budget $Budget
        if (Test-IngestStop -State $state -Page $projects) { return $state }
        foreach ($project in $projects.Item) {
            $projectId = Get-IngestItemId -Item $project
            if ($null -eq $projectId) { continue }
            $definitions = Get-IngestPage -Context $Context -Path "$projectId/jobDefinitions" -Api $api -Budget $Budget
            if (Test-IngestStop -State $state -Page $definitions) { return $state }
            foreach ($definition in $definitions.Item) {
                $definitionId = Get-IngestItemId -Item $definition
                if ($null -eq $definitionId) { continue }
                $runs = Get-IngestPage -Context $Context -Path "$definitionId/jobRuns" -Api $api -Budget $Budget
                if (Test-IngestStop -State $state -Page $runs) { return $state }
                if ($runs.Truncated) { continue }
                $state.Unit.Add((Get-StorageMoverUnit -Ref $definitionId -Run $runs.Item))
            }
        }
    }
    $state
}

function Get-FileSyncUnit {
    # One server endpoint as { Ref, Health, LastSuccess }: Health is error for the word Error, other for any other word, and nothing when there is no word;
    # the last success is the last successful upload only (a download is not an ingest).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Ref,
        [AllowNull()][object]$Endpoint
    )

    $syncStatus = Get-IngestProperty -Item $Endpoint -Name 'syncStatus'
    $word = Get-IngestMember -InputObject $syncStatus -Name 'combinedHealth'
    $health = ''
    if ($word -is [string] -and -not [string]::Equals($word, $script:SyncHealthy, [System.StringComparison]::Ordinal)) {
        $health = if ([string]::Equals($word, $script:SyncError, [System.StringComparison]::Ordinal)) { 'error' } else { 'other' }
    }
    $upload = Get-IngestMember -InputObject $syncStatus -Name 'uploadStatus'
    [pscustomobject]@{ Ref = $Ref; Health = $health; LastSuccess = (ConvertTo-IngestInstant -Value (Get-IngestMember -InputObject $upload -Name 'lastSyncSuccessTimestamp')) }
}

function Read-FileSyncState {
    # Reads the storage sync services, their registered servers and the server endpoints of every sync group: { Reason, Unit[], Agent[], Truncated }.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [Parameter(Mandatory)][string]$Subscription,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ResourceId,
        [Parameter(Mandatory)][pscustomobject]$Budget,
        [Parameter(Mandatory)][datetime]$Now
    )

    $api = Get-ConnectApiVersion -Service 'storagesync'
    $state = [pscustomobject]@{ Reason = ''; Unit = [System.Collections.Generic.List[object]]::new(); Agent = [System.Collections.Generic.List[object]]::new(); Truncated = $false }
    $root = Get-IngestRoot -Context $Context -Subscription $Subscription -ResourceId $ResourceId -Budget $Budget -Api $api -Collection 'Microsoft.StorageSync/storageSyncServices'
    if (Test-IngestStop -State $state -Page ([pscustomobject]@{ Reason = $root.Reason; Truncated = $root.Truncated })) { return $state }
    foreach ($servicePath in $root.Id) {
        $servers = Get-IngestPage -Context $Context -Path "$servicePath/registeredServers" -Api $api -Budget $Budget
        if (Test-IngestStop -State $state -Page $servers) { return $state }
        foreach ($server in $servers.Item) {
            $serverId = Get-IngestItemId -Item $server
            if ($null -eq $serverId) { continue }
            $beat = ConvertTo-IngestInstant -Value (Get-IngestProperty -Item $server -Name 'lastHeartBeat')
            $state.Agent.Add([pscustomobject]@{ Ref = $serverId; Reporting = ($null -ne $beat -and ($Now - $beat).TotalSeconds -le $script:HeartbeatSeconds) })
        }
        $groups = Get-IngestPage -Context $Context -Path "$servicePath/syncGroups" -Api $api -Budget $Budget
        if (Test-IngestStop -State $state -Page $groups) { return $state }
        foreach ($group in $groups.Item) {
            $groupId = Get-IngestItemId -Item $group
            if ($null -eq $groupId) { continue }
            $endpoints = Get-IngestPage -Context $Context -Path "$groupId/serverEndpoints" -Api $api -Budget $Budget
            if (Test-IngestStop -State $state -Page $endpoints) { return $state }
            foreach ($endpoint in $endpoints.Item) {
                $endpointId = Get-IngestItemId -Item $endpoint
                if ($null -ne $endpointId) { $state.Unit.Add((Get-FileSyncUnit -Ref $endpointId -Endpoint $endpoint)) }
            }
        }
    }
    $state
}

function Get-IngestUnitFinding {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][hashtable]$Rule,
        [Parameter(Mandatory)][string]$Ref
    )

    [pscustomobject][ordered]@{
        id          = $Rule.id
        severity    = $Rule.severity
        category    = $Rule.category
        title       = $Rule.title
        resourceRef = (ConvertTo-ConnectBoundedText -Text $Ref -MaxChars 512)
        remediation = $Rule.remediation
    }
}

function Get-IngestAssessment {
    # The findings and the lag of the units that were read: a health finding for a unit that is not healthy, a stale finding for a unit whose last success is
    # older than the RPO target (or that has none) when a target is given, and the age in whole seconds of the stalest last success.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Unit,
        [Parameter(Mandatory)][AllowNull()][object]$RpoSeconds,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][hashtable]$Rule
    )

    $finding = [System.Collections.Generic.List[object]]::new()
    $lag = $null
    $withSuccess = 0
    foreach ($entry in $Unit) {
        if ($entry.Health.Length -gt 0) { $finding.Add((Get-IngestUnitFinding -Rule $Rule.Health[$entry.Health] -Ref $entry.Ref)) }
        $age = $null
        if ($null -ne $entry.LastSuccess) {
            $age = [long][System.Math]::Max([double]0, [System.Math]::Floor(($Now - $entry.LastSuccess).TotalSeconds))
            $withSuccess++
            if ($null -eq $lag -or $age -gt $lag) { $lag = $age }
        }
        if ($null -ne $RpoSeconds -and ($null -eq $age -or $age -gt $RpoSeconds)) { $finding.Add((Get-IngestUnitFinding -Rule $Rule.Stale -Ref $entry.Ref)) }
    }
    [pscustomobject]@{ Finding = $finding.ToArray(); LagSeconds = $lag; WithSuccess = $withSuccess }
}

function Get-IngestStageResult {
    # The native stage-module result of an ingest module. A Reason makes it unavailable; otherwise it is partial(timeout) when a read was cut short, partial(customer-config)
    # when there is no RPO target (the RPO checks are skipped) and complete when both checks were made for every unit. The lag is the one measurement ingest.lag.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ModuleId,
        [Parameter(Mandatory)][string]$SourceName,
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][datetime]$Now,
        [string]$Reason = '',
        [AllowEmptyCollection()][object[]]$Finding = @(),
        [AllowNull()][object]$LagSeconds = $null,
        [int]$UnitCount = 0,
        [bool]$RpoChecked = $false,
        [bool]$Truncated = $false
    )

    $common = @{ Stage = 'protect'; ModuleId = $ModuleId; ModuleClass = 'protection-posture'; Maturity = 'ga'; Source = [string[]]@($SourceName); StartedAt = $Started; CompletedAt = [datetime]::UtcNow }
    if ($Reason.Length -gt 0) { return New-StageModuleResult @common -CoverageState unavailable -Reason $Reason -Finding $Finding }
    $measurement = @(New-StageMeasurement -Name 'ingest.lag' -Value $LagSeconds -Unit 's' -Source platform -ObservedAt $Now)
    $timedOut = if ($Truncated) { 1 } else { 0 }
    $scope = @{ unit = 'check'; total = (2 * $UnitCount + $timedOut); inspected = ($UnitCount * $(if ($RpoChecked) { 2 } else { 1 })); skipped = $(if ($RpoChecked) { 0 } else { $UnitCount }); timedOut = $timedOut; failed = 0 }
    if ($Truncated) { return New-StageModuleResult @common -CoverageState partial -Reason timeout -Scope $scope -Finding $Finding -Measurement $measurement }
    if (-not $RpoChecked) { return New-StageModuleResult @common -CoverageState partial -Reason customer-config -Scope $scope -Finding $Finding -Measurement $measurement }
    New-StageModuleResult @common -CoverageState complete -Scope $scope -Finding $Finding -Measurement $measurement
}

function Get-IngestSubscription {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Context)

    $value = Get-IngestMember -InputObject $Context -Name 'SubscriptionId'
    if ($value -isnot [string] -or $value -cnotmatch ('\A' + $script:Guid + '\z')) { throw (Get-IngestErrorRecord -Message $script:Text.Context) }
    $value
}

function Invoke-IngestModule {
    # The one flow of both ingest modules: options, read, then the first of agent-offline and no-ingest-run that applies, else the assessment.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('storage-mover', 'file-sync', IgnoreCase = $false)][string]$Service,
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [Parameter(Mandatory)][AllowNull()][object]$Option,
        [Parameter(Mandatory)][datetime]$Now
    )

    $started = [datetime]::UtcNow
    $moduleProfile = $script:IngestProfile[$Service]
    $subscription = Get-IngestSubscription -Context $Context
    $base = @{ ModuleId = $moduleProfile.ModuleId; SourceName = $moduleProfile.Source; Started = $started; Now = $Now }
    if (-not (Test-IngestOption -Service $Service -Option $Option).Valid) { return Get-IngestStageResult @base -Reason 'customer-config' }
    $rpo = ConvertTo-IngestRpoTarget -Text (Get-IngestMember -InputObject $Option -Name 'rpoTarget')
    $resourceId = ConvertTo-IngestResourceId -Value (Get-IngestMember -InputObject $Option -Name $moduleProfile.IdOption) -Service $Service
    $budget = [pscustomobject]@{ Remaining = $script:MaxCall }
    if ([string]::Equals($Service, 'storage-mover', [System.StringComparison]::Ordinal)) { $state = Read-StorageMoverState -Context $Context -Subscription $subscription -ResourceId $resourceId -Budget $budget }
    else { $state = Read-FileSyncState -Context $Context -Subscription $subscription -ResourceId $resourceId -Budget $budget -Now $Now }

    if ($state.Reason.Length -gt 0) {
        if (-not ([string]::Equals($state.Reason, 'timeout', [System.StringComparison]::Ordinal) -and $state.Unit.Count -gt 0)) { return Get-IngestStageResult @base -Reason $state.Reason }
        $state.Truncated = $true
    }
    if ($state.Unit.Count -eq 0 -and $state.Truncated) { return Get-IngestStageResult @base -Reason 'timeout' }
    $offline = @($state.Agent | Where-Object { -not $_.Reporting })
    $agentFinding = @()
    if ($null -ne $moduleProfile.Agent) { $agentFinding = @($offline | ForEach-Object { Get-IngestUnitFinding -Rule $moduleProfile.Agent -Ref $_.Ref }) }
    if ($state.Agent.Count -gt 0 -and $offline.Count -eq $state.Agent.Count) { return Get-IngestStageResult @base -Reason 'agent-offline' -Finding $agentFinding }

    $assessment = Get-IngestAssessment -Unit $state.Unit.ToArray() -RpoSeconds $rpo -Now $Now -Rule $moduleProfile
    if ($state.Unit.Count -eq 0 -or $assessment.WithSuccess -eq 0) {
        $health = Get-IngestAssessment -Unit $state.Unit.ToArray() -RpoSeconds $null -Now $Now -Rule $moduleProfile
        return Get-IngestStageResult @base -Reason 'no-ingest-run' -Finding (@($agentFinding) + @($health.Finding))
    }
    Get-IngestStageResult @base -Finding (@($agentFinding) + @($assessment.Finding)) -LagSeconds $assessment.LagSeconds -UnitCount $state.Unit.Count -RpoChecked ($null -ne $rpo) -Truncated $state.Truncated
}

function ConvertTo-IngestUtc {
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][datetime]$Value)

    if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
    $Value.ToUniversalTime()
}

function Get-StorageMoverIngestResult {
    <#
    .SYNOPSIS
        The result of the stage module storage-mover-ingest: the health of the Storage Mover ingest of a subscription (or of one Storage Mover), read-only.

    .DESCRIPTION
        Reads Storage Movers, their agents, projects, job definitions and job runs with GET only, through Invoke-ScanAzRest, and returns one native stage-module
        result. Coverage: customer-config (an option is not usable), role (401 or 403), engine-error, timeout, agent-offline (agents exist and none reports),
        no-ingest-run (no job definition has a successful run with a usable end time), else complete, or partial(customer-config) when there is no RPO target
        and partial(timeout) when a read was cut short (a limit of 20 pages or 200 items for one list, 400 calls for the read, or the deadline: a job definition
        whose runs were cut short is not evaluated, so it is never reported stale for runs that were not read). Findings: ingest-job-failed (the latest run of a
        job definition failed), ingest-agent-offline (an agent does not report) and ingest-stale (a last success older than the RPO target, or none). The lag
        is the measurement ingest.lag, in seconds, of the stalest job definition (now minus the end of its last successful run, never negative); it is no finding.

    .PARAMETER Context
        The stage context (SubscriptionId and DeadlineUtc are read).

    .PARAMETER Option
        rpoTarget ('' or a whole number and m, h or d) and storageMoverId ('' for every Storage Mover of the subscription, or the resource id of one).

    .PARAMETER Now
        The time that ages are measured against; the default is now.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Option,
        [datetime]$Now = [datetime]::UtcNow
    )

    Invoke-IngestModule -Service 'storage-mover' -Context $Context -Option $Option -Now (ConvertTo-IngestUtc -Value $Now)
}

function Get-FileSyncIngestResult {
    <#
    .SYNOPSIS
        The result of the stage module file-sync-ingest: the health of the Azure File Sync ingest of a subscription (or of one service), read-only.

    .DESCRIPTION
        Reads storage sync services, registered servers, sync groups and server endpoints with GET only, through Invoke-ScanAzRest, and returns one native
        result with the coverage rules of Get-StorageMoverIngestResult: agent-offline when registered servers exist and none has a heartbeat of the last
        hour, no-ingest-run when no server endpoint has a successful upload with a usable time. Findings: sync-unhealthy (a server endpoint whose combined health
        is Error, high, or any other word than Healthy, medium) and server-endpoint-stale (the last successful upload older than the RPO target, or none). The
        lag is ingest.lag, in seconds, of the stalest server endpoint's last successful upload (a download is not an ingest); it is no finding.

    .PARAMETER Context
        The stage context (SubscriptionId and DeadlineUtc are read).

    .PARAMETER Option
        rpoTarget ('' or a whole number and m, h or d) and storageSyncServiceId ('' for every storage sync service of the subscription, or the resource id of one).

    .PARAMETER Now
        The time that ages are measured against; the default is now.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Option,
        [datetime]$Now = [datetime]::UtcNow
    )

    Invoke-IngestModule -Service 'file-sync' -Context $Context -Option $Option -Now (ConvertTo-IngestUtc -Value $Now)
}

Export-ModuleMember -Function Get-IngestPathRecommendation, Get-StorageMoverIngestResult, Get-FileSyncIngestResult, Test-IngestOption
