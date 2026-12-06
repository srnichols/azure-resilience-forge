#Requires -Version 7.4

<#
.SYNOPSIS
    The recommendation engine of Forge Connect Tier A: a discovery report in, the Tier A steps to add out. No partner is ever needed.

.DESCRIPTION
    Three exported functions:

      Get-ConnectRecommendation -Report [-Options]   { tier, partnerRequired, steps[], optional[], findings[] }; always tier A and no partner
      Test-ConnectRecommendation -Recommendation     { valid, problems[] }: the rules below as a check of a recommendation; it never throws
      Read-ConnectRecommendReport -Path              the one reader of the report file for the stage module (a validated path, a bounded size, a secret-free object)

    The report is a ConnectDiscoveryReport 2.0, read by name and by exact value: a member is looked up with an ordinal compare, a value that
    drives a decision is one of a closed list of words, and any other member, a partner key included, is never read and never copied. The answer is built
    from the tables of this file only, so no word of the report reaches it. A section that is missing, or that holds a value that no rule can decide, is named by
    the finding discovery-incomplete and makes no recommendation: there is no guess.

    The rules, in the order of the answer (Arc, gateway, connectivity, MARS, Defender):
      Arc absent or disconnected                      arc-onboard
      a blocked required endpoint (or preferGateway)  arc-gateway-create and arc-gateway-attach, unless the machine already has a gateway
      a plan that onboards or attaches Arc            ends that group with connectivity-validate
      Windows, not Server Core, no registered MARS    mars-install, mars-register, mars-encrypt (manual, host only) and mars-policy (manual)
      Server Core                                     the finding mars-server-core-unsupported (points to Azure File Sync and to a MABS protection agent)
      not Windows                                     the finding mars-windows-only (points to Azure Storage Mover)
      Hyper-V or VMware                               the optional manual item mabs-protect, labelled with the MABS v4 requirements
      Defender for Servers not enabled                the manual step defender-review (never automated)
      file sources                                    the optional items storage-mover-ingest and file-sync-ingest, by the module id only
      the discovery limits                            findings with the id of the limit
    A preview item (an item whose maturity is not ga) is offered only in optional[], labelled preview, and only when the owner sets allowPreviewSources; nothing is
    ever required, and the preview transport of Arc is not offered.

    A typed error is a terminating ErrorRecord whose FullyQualifiedErrorId is its name, thrown with throw; no message holds an id, a host name,
    a path or a secret. The module writes to no stream, reads a file only in Read-ConnectRecommendReport and reaches no network.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ConnectCommon.psm1')

$script:Ordinal = [System.StringComparison]::Ordinal

function New-OrdinalSet {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.HashSet[string]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Value)
    , [System.Collections.Generic.HashSet[string]]::new($Value, [System.StringComparer]::Ordinal)
}

# Arc gateway is treated as generally available from the documented agent version. An item whose maturity is not ga leaves steps[]
# and is offered in optional[] only when the owner allows preview items.
$script:ArcGatewayMaturity = 'ga'

$script:MaxReportBytes = 1048576
$script:MaxPathLength = 1024

# The closed words of the report. A value outside them cannot be decided. unknown is a word of the report and is never a decision.
$script:HostOs = New-OrdinalSet -Value @('windows', 'linux', 'macos')
$script:Hypervisor = New-OrdinalSet -Value @('hyper-v', 'vmware', 'none')
$script:ArcState = New-OrdinalSet -Value @('connected', 'disconnected', 'absent')
$script:DefenderState = New-OrdinalSet -Value @('enabled', 'not-enabled')
$script:CheckState = New-OrdinalSet -Value @('pass', 'fail', 'unavailable', 'not-applicable')
$script:SourceKind = New-OrdinalSet -Value @('smb-share', 'nfs-export', 'windows-volume', 's3-bucket')
$script:SmbProtocol = New-OrdinalSet -Value @('smb1', 'smb2', 'smb3')
$script:NfsProtocol = New-OrdinalSet -Value @('nfs3', 'nfs4')
$script:FileSystem = New-OrdinalSet -Value @('ntfs', 'refs', 'fat', 'other')
$script:LimitId = New-OrdinalSet -Value @('scvmm-onboarding-ended', 'arc-sql-not-vaulted', 'azure-local-mabs-route')
$script:GatewaySetCheck = 'endpoint-gateway-set'
$script:EndpointPrefix = 'endpoint-'

# The seven sections of the report that the rules read, in the order that discovery-incomplete names them.
$script:SectionName = [string[]]@('host', 'arc', 'connectivity', 'backup', 'defender', 'sources', 'limits')

# The order of every item of the answer: steps[] and optional[] are cut from this list, so the same report always gives the same plan.
$script:ItemOrder = [string[]]@(
    'arc-onboard', 'arc-gateway-create', 'arc-gateway-attach', 'connectivity-validate', 'mars-install', 'mars-register', 'mars-encrypt', 'mars-policy', 'defender-review',
    'mabs-protect', 'storage-mover-ingest', 'file-sync-ingest', 'arc-sql-backup', 'storage-mover-preview-sources'
)
$script:StepId = New-OrdinalSet -Value @('arc-onboard', 'arc-gateway-create', 'arc-gateway-attach', 'connectivity-validate', 'mars-install', 'mars-register', 'mars-encrypt', 'mars-policy', 'defender-review')
$script:OptionalOnlyId = New-OrdinalSet -Value @('mabs-protect', 'storage-mover-ingest', 'file-sync-ingest', 'arc-sql-backup', 'storage-mover-preview-sources')
$script:PreviewId = New-OrdinalSet -Value @('arc-sql-backup', 'storage-mover-preview-sources')
$script:FindingOrder = [string[]]@(
    'discovery-incomplete', 'mars-windows-only', 'mars-server-core-unsupported', 'smb1-unsupported', 'file-sync-unsupported',
    'scvmm-onboarding-ended', 'arc-sql-not-vaulted', 'azure-local-mabs-route'
)
$script:Severity = New-OrdinalSet -Value @('critical', 'high', 'medium', 'low', 'info')
$script:ItemKind = New-OrdinalSet -Value @('automated', 'manual-guided')
$script:ItemRunsOn = New-OrdinalSet -Value @('control', 'host')
$script:ItemMaturity = New-OrdinalSet -Value @('ga', 'preview')

# The step texts and venue choices are owned by this module; Gateway marks the two steps whose maturity is
# the one constant above. No text holds a value of the report, a name, a secret, a PIN or a passphrase.
$script:ItemDefinition = @{
    'arc-onboard'                   = @{
        Kind = 'automated'; RunsOn = 'host'; Maturity = 'ga'; Gateway = $false
        Why = 'Azure Arc is not installed or not connected on this machine, so Azure cannot see or manage it.'
        Prerequisite = 'An interactive sign-in at the machine (device code or Azure CLI) with a role that may onboard Arc-enabled servers; no secret is stored.'
    }
    'arc-gateway-create'            = @{
        Kind = 'automated'; RunsOn = 'control'; Maturity = 'ga'; Gateway = $true
        Why = 'A required Arc endpoint is blocked (or the owner prefers it). An Arc gateway reduces the outbound endpoints to a small set that a firewall can allow.'
        Prerequisite = 'The Azure Arc gateway manager role in the subscription; Arc gateways exist in the public cloud only.'
    }
    'arc-gateway-attach'            = @{
        Kind = 'automated'; RunsOn = 'control'; Maturity = 'ga'; Gateway = $true
        Why = 'The machine must use the gateway: pass its id when a new machine connects, or update the settings of a connected machine (portal, Azure CLI or Azure PowerShell).'
        Prerequisite = 'arc-gateway-create is done.'
    }
    'connectivity-validate'         = @{
        Kind = 'automated'; RunsOn = 'host'; Maturity = 'ga'; Gateway = $false
        Why = 'After Arc is onboarded or attached to a gateway, check that the machine reaches every endpoint that it needs.'
        Prerequisite = 'The Arc agent is installed on the machine.'
    }
    'mars-install'                  = @{
        Kind = 'automated'; RunsOn = 'host'; Maturity = 'ga'; Gateway = $false
        Why = 'No MARS agent is registered to a vault on this Windows machine, so its files and folders are not backed up to Azure.'
        Prerequisite = 'A supported 64-bit Windows version that is not Server Core, and the agent installer from a source that the owner trusts.'
    }
    'mars-register'                 = @{
        Kind = 'automated'; RunsOn = 'host'; Maturity = 'ga'; Gateway = $false
        Why = 'Register the MARS agent to the Recovery Services vault so that it can back up to Azure.'
        Prerequisite = 'mars-install is done. The owner supplies the vault credential file at the machine; it is never stored.'
    }
    'mars-encrypt'                  = @{
        Kind = 'manual-guided'; RunsOn = 'host'; Maturity = 'ga'; Gateway = $false
        Why = 'MARS encrypts its backups with a passphrase that only the owner holds, and the owner sets it at the machine. If the vault asks for a Security PIN, the Azure portal is the only place that generates it (the vault, Settings, Properties, Security PIN, Generate); it is typed at a masked prompt and never stored.'
        Prerequisite = 'mars-register is done and the owner is at the machine.'
    }
    'mars-policy'                   = @{
        Kind = 'manual-guided'; RunsOn = 'host'; Maturity = 'ga'; Gateway = $false
        Why = 'Choose what the MARS agent backs up, when it runs and how long it keeps its recovery points. Forge never changes a backup policy.'
        Prerequisite = 'mars-register and mars-encrypt are done.'
    }
    'defender-review'               = @{
        Kind = 'manual-guided'; RunsOn = 'control'; Maturity = 'ga'; Gateway = $false
        Why = 'Microsoft Defender for Servers is not enabled for this machine. Review the plan in Microsoft Defender for Cloud; Forge never enables it.'
        Prerequisite = 'A role that can read the Defender for Cloud plans of the subscription.'
    }
    'mabs-protect'                  = @{
        Kind = 'manual-guided'; RunsOn = 'host'; Maturity = 'ga'; Gateway = $false
        Why = 'This machine hosts virtual machines (Hyper-V or VMware). Microsoft Azure Backup Server (MABS) can protect them and send the backups to a vault.'
        Prerequisite = 'MABS v4 needs Windows Server 2022 or 2019, not Server Core, on a dedicated machine (on premises or an Azure VM), and it cannot protect public-cloud VMs.'
    }
    'storage-mover-ingest'          = @{
        Kind = 'manual-guided'; RunsOn = 'control'; Maturity = 'ga'; Gateway = $false
        Why = 'A network share (SMB or NFS) or an Amazon S3 bucket can be copied to Azure with Azure Storage Mover; the module storage-mover-ingest reports the health of that ingest.'
        Prerequisite = 'An Azure Storage Mover resource with an agent that can reach the source (agentless SMB needs private connectivity and credentials in Key Vault).'
    }
    'file-sync-ingest'              = @{
        Kind = 'manual-guided'; RunsOn = 'control'; Maturity = 'ga'; Gateway = $false
        Why = 'A directly attached NTFS volume of a Windows Server can be synchronised to Azure Files with Azure File Sync; the module file-sync-ingest reports the health of that sync.'
        Prerequisite = 'Windows Server 2016 to 2025 with the Azure File Sync agent, in the same tenant as the storage sync service.'
    }
    'arc-sql-backup'                = @{
        Kind = 'manual-guided'; RunsOn = 'host'; Maturity = 'preview'; Gateway = $false
        Why = 'Arc-enabled SQL Server can write automated backups to local storage or a network share (preview). They are not stored in a vault.'
        Prerequisite = 'An Arc-enabled SQL Server instance. This is a preview feature, offered because the owner chose to see preview items.'
    }
    'storage-mover-preview-sources' = @{
        Kind = 'manual-guided'; RunsOn = 'control'; Maturity = 'preview'; Gateway = $false
        Why = 'Azure Storage Mover also lists Google Cloud Storage (through S3 compatibility) and AWS FSx for SMB as sources; both are preview features.'
        Prerequisite = 'An Azure Storage Mover resource. These sources are preview features, offered because the owner chose to see preview items.'
    }
}

$script:FindingDefinition = @{
    'discovery-incomplete'         = @{
        Severity = 'low'
        Title = 'The discovery report is incomplete, so nothing was recommended from the sections that are listed.'
        Remediation = 'Run discovery again with both halves (the host and Azure), then give this tool the new report.'
    }
    'mars-windows-only'            = @{
        Severity = 'info'
        Title = 'The MARS agent runs on Windows only.'
        Remediation = 'For file data on this machine use Azure Storage Mover with an NFS or SMB source (module storage-mover-ingest).'
    }
    'mars-server-core-unsupported' = @{
        Severity = 'info'
        Title = 'The MARS agent does not support Windows Server Core.'
        Remediation = 'For file data use Azure File Sync (module file-sync-ingest), which supports Server Core, or protect the server with a MABS protection agent (item mabs-protect).'
    }
    'smb1-unsupported'             = @{
        Severity = 'info'
        Title = 'Azure Storage Mover does not support SMB 1.x.'
        Remediation = 'Move the share to SMB 2.x or 3.x, then use Azure Storage Mover (module storage-mover-ingest).'
    }
    'file-sync-unsupported'        = @{
        Severity = 'info'
        Title = 'Azure File Sync supports only directly attached NTFS volumes.'
        Remediation = 'ReFS and FAT volumes are not supported. For the data on such a volume use an SMB share with Azure Storage Mover (module storage-mover-ingest).'
    }
    'scvmm-onboarding-ended'       = @{
        Severity = 'info'
        Title = 'Arc-enabled System Center Virtual Machine Manager accepts no new onboardings after October 2026.'
        Remediation = 'Use Azure Arc-enabled servers for these machines (step arc-onboard).'
    }
    'arc-sql-not-vaulted'          = @{
        Severity = 'info'
        Title = 'Arc-enabled SQL Server automated backups are not stored in a vault.'
        Remediation = 'They go to local storage or a network share and are a preview feature; they do not reach a Recovery Services vault.'
    }
    'azure-local-mabs-route'       = @{
        Severity = 'info'
        Title = 'Azure Local virtual machines: the documented backup route is Microsoft Azure Backup Server (MABS).'
        Remediation = 'Whether Azure Backup can back them up natively is not stated either way on the pages checked. Use MABS at host or guest level (item mabs-protect).'
    }
}

function Get-ConnectErrorRecord {
    <#
    .SYNOPSIS
        A terminating ErrorRecord whose FullyQualifiedErrorId is the given typed-error name. The message is fixed text.
        The module-local builder keeps this module's error shape explicit.
    #>
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function New-ReportError {
    <#
    .SYNOPSIS
        The typed error of a report or an option that cannot be used. A closed reason word rides in Exception.Data['Reason']; the message names nothing of the input.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message,
        [string]$Id = 'ConnectConfigError'
    )

    $record = Get-ConnectErrorRecord -Id $Id -Message $Message
    $record.Exception.Data['Reason'] = $Reason
    $record
}

function Get-ReportMember {
    <#
    .SYNOPSIS
        One member of a dictionary or an object, looked up with an ordinal compare: { Found, Value }. Anything else has no member.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($entry in $InputObject.GetEnumerator()) {
            if ([string]::Equals([string]$entry.Key, $Name, $script:Ordinal)) { return [pscustomobject]@{ Found = $true; Value = $entry.Value } }
        }
    }
    elseif ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $InputObject.PSObject.Properties) {
            if ([string]::Equals($property.Name, $Name, $script:Ordinal)) { return [pscustomobject]@{ Found = $true; Value = $property.Value } }
        }
    }
    [pscustomobject]@{ Found = $false; Value = $null }
}

function Test-ReportObject {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]
}

function Test-ReportList {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IList] -and $Value -isnot [string]
}

function Get-ReportSection {
    <#
    .SYNOPSIS
        The object under a name, or $null when the member is absent or is not an object.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Report, [Parameter(Mandatory)][string]$Name)

    $member = Get-ReportMember -InputObject $Report -Name $Name
    if ($member.Found -and (Test-ReportObject -Value $member.Value)) { return $member.Value }
    $null
}

function Get-Word {
    <#
    .SYNOPSIS
        The text of a member when it is one of the closed words, else $null. A word is compared as it stands: another letter case, a space or an invisible character is no word.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Section, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Allowed)

    $member = Get-ReportMember -InputObject $Section -Name $Name
    if ($member.Found -and $member.Value -is [string] -and $Allowed.Contains($member.Value)) { return [string]$member.Value }
    $null
}

function Get-RecommendOption {
    <#
    .SYNOPSIS
        The two options that the rules read, as booleans: a null or an absent option is false; a value that is not a boolean is ConnectConfigError.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Options)

    $result = [ordered]@{ allowPreviewSources = $false; preferGateway = $false }
    if ($null -eq $Options) { return [pscustomobject]$result }
    if ($Options -isnot [System.Collections.IDictionary]) { throw (New-ReportError -Reason 'options' -Message 'The options are not a dictionary.') }
    foreach ($name in @($result.Keys)) {
        $member = Get-ReportMember -InputObject $Options -Name $name
        if (-not $member.Found -or $null -eq $member.Value) { continue }
        if ($member.Value -isnot [bool]) { throw (New-ReportError -Reason 'options' -Message 'An option of the recommendation must be a boolean.') }
        $result[$name] = [bool]$member.Value
    }
    [pscustomobject]$result
}

function Add-RecommendItem {
    <#
    .SYNOPSIS
        Puts one item into the plan, unless it is a preview item that the owner did not allow: an item whose maturity is not ga is offered only in optional[] and only then.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][string]$Id)

    $definition = $script:ItemDefinition[$Id]
    $maturity = if ($definition.Gateway) { $script:ArcGatewayMaturity } else { $definition.Maturity }
    if (-not [string]::Equals($maturity, 'ga', $script:Ordinal)) {
        if (-not $State.AllowPreview) { return }
        [void]$State.Optional.Add($Id)
        return
    }
    if ($script:OptionalOnlyId.Contains($Id)) { [void]$State.Optional.Add($Id) } else { [void]$State.Step.Add($Id) }
}

function Get-SourceDecision {
    <#
    .SYNOPSIS
        What one entry of sources[] decides: { Decidable, Item, Finding, FileSource }. Only the closed words are read; nothing of the entry is copied.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Source)

    $decision = [pscustomobject]@{ Decidable = $false; Item = ''; Finding = ''; FileSource = $false }
    if (-not (Test-ReportObject -Value $Source)) { return $decision }
    $kind = Get-Word -Section $Source -Name 'kind' -Allowed $script:SourceKind
    if ($null -eq $kind) { return $decision }
    $protocol = Get-ReportMember -InputObject $Source -Name 'protocol'
    $hasProtocol = $protocol.Found -and $null -ne $protocol.Value
    switch ($kind) {
        'smb-share' {
            if ($hasProtocol -and -not ($protocol.Value -is [string] -and $script:SmbProtocol.Contains($protocol.Value))) { return $decision }
            $decision.Decidable = $true
            $decision.FileSource = $true
            if ($hasProtocol -and [string]::Equals([string]$protocol.Value, 'smb1', $script:Ordinal)) { $decision.Finding = 'smb1-unsupported' } else { $decision.Item = 'storage-mover-ingest' }
        }
        'nfs-export' {
            if ($hasProtocol -and -not ($protocol.Value -is [string] -and $script:NfsProtocol.Contains($protocol.Value))) { return $decision }
            $decision.Decidable = $true
            $decision.FileSource = $true
            $decision.Item = 'storage-mover-ingest'
        }
        's3-bucket' {
            $decision.Decidable = $true
            $decision.FileSource = $true
            $decision.Item = 'storage-mover-ingest'
        }
        'windows-volume' {
            $fileSystem = Get-Word -Section $Source -Name 'fileSystem' -Allowed $script:FileSystem
            if ($null -eq $fileSystem) { return $decision }
            $decision.Decidable = $true
            $decision.FileSource = $true
            if ([string]::Equals($fileSystem, 'ntfs', $script:Ordinal)) { $decision.Item = 'file-sync-ingest' } else { $decision.Finding = 'file-sync-unsupported' }
        }
    }
    $decision
}

function New-RecommendItem {
    <#
    .SYNOPSIS
        One step or optional item, built from the table: { id, kind, runsOn, why, prerequisite, maturity }.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Id)

    $definition = $script:ItemDefinition[$Id]
    $maturity = if ($definition.Gateway) { $script:ArcGatewayMaturity } else { $definition.Maturity }
    [pscustomobject][ordered]@{ id = $Id; kind = $definition.Kind; runsOn = $definition.RunsOn; why = $definition.Why; prerequisite = $definition.Prerequisite; maturity = $maturity }
}

function New-RecommendFinding {
    <#
    .SYNOPSIS
        One finding, built from the table: { id, severity, title, remediation }, and for discovery-incomplete the sections that it names.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Id, [string[]]$Section = @())

    $definition = $script:FindingDefinition[$Id]
    $finding = [ordered]@{ id = $Id; severity = $definition.Severity; title = $definition.Title; remediation = $definition.Remediation }
    if ([string]::Equals($Id, 'discovery-incomplete', $script:Ordinal)) { $finding['sections'] = [string[]]@($Section) }
    [pscustomobject]$finding
}

function Get-ConnectRecommendation {
    <#
    .SYNOPSIS
        The Tier A steps to add for a discovery report: { tier, partnerRequired, steps[], optional[], findings[] }.

    .DESCRIPTION
        Always tier A and partnerRequired false. A step is { id, kind, runsOn, why, prerequisite, maturity }; steps[] holds the ga steps in the order Arc, gateway, connectivity,
        MARS, Defender; optional[] holds the manual and the preview items. Nothing is required. A partner key of the report is ignored and never echoed, a missing or undecidable
        section is the finding discovery-incomplete, and the same report always gives the same answer. The report is not changed.

    .PARAMETER Report
        A ConnectDiscoveryReport 2.0 as an object or a dictionary; anything else is ConnectConfigError.

    .PARAMETER Options
        A dictionary: allowPreviewSources (offer the preview items in optional[]) and preferGateway (give the Arc gateway although no endpoint is blocked), both booleans.
        Any other key is ignored; a value that is not a boolean is ConnectConfigError.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object]$Report,
        [AllowNull()][object]$Options = $null
    )

    if (-not (Test-ReportObject -Value $Report)) { throw (New-ReportError -Reason 'not-object' -Message 'The discovery report is not an object.') }
    $option = Get-RecommendOption -Options $Options
    $state = [pscustomobject]@{
        AllowPreview = $option.allowPreviewSources
        Step         = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        Optional     = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        Finding      = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        Incomplete   = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    }

    # host
    $hostSection = Get-ReportSection -Report $Report -Name 'host'
    $hostOs = Get-Word -Section $hostSection -Name 'os' -Allowed $script:HostOs
    $hypervisor = Get-Word -Section $hostSection -Name 'hypervisor' -Allowed $script:Hypervisor
    $serverCore = $null
    $coreMember = Get-ReportMember -InputObject $hostSection -Name 'isServerCore'
    if ($coreMember.Found -and $coreMember.Value -is [bool]) { $serverCore = [bool]$coreMember.Value }
    $needsCore = [string]::Equals([string]$hostOs, 'windows', $script:Ordinal)
    if ($null -eq $hostOs -or $null -eq $hypervisor -or ($needsCore -and $null -eq $serverCore)) { [void]$state.Incomplete.Add('host') }

    # arc
    $arcSection = Get-ReportSection -Report $Report -Name 'arc'
    $arcState = Get-Word -Section $arcSection -Name 'state' -Allowed $script:ArcState
    $gatewayKnown = $false
    $gatewayAttached = $false
    $gatewayMember = Get-ReportMember -InputObject $arcSection -Name 'gatewayId'
    if ($null -ne $arcSection -and $gatewayMember.Found -and ($null -eq $gatewayMember.Value -or $gatewayMember.Value -is [string])) {
        $gatewayKnown = $true
        $gatewayAttached = -not [string]::IsNullOrWhiteSpace([string]$gatewayMember.Value)
    }
    if ($null -eq $arcState -or -not $gatewayKnown) { [void]$state.Incomplete.Add('arc') }

    # connectivity: the checks that can be read count, and one that cannot be read (or that could not run) names the section
    $blocked = 0
    $connectivity = Get-ReportSection -Report $Report -Name 'connectivity'
    $checks = Get-ReportMember -InputObject $connectivity -Name 'checks'
    if ($null -eq $connectivity -or -not $checks.Found -or -not (Test-ReportList -Value $checks.Value)) { [void]$state.Incomplete.Add('connectivity') }
    else {
        foreach ($check in $checks.Value) {
            $checkId = Get-ReportMember -InputObject $check -Name 'id'
            $checkState = Get-Word -Section $check -Name 'state' -Allowed $script:CheckState
            if (-not (Test-ReportObject -Value $check) -or -not $checkId.Found -or $checkId.Value -isnot [string] -or $null -eq $checkState -or [string]::Equals($checkState, 'unavailable', $script:Ordinal)) {
                [void]$state.Incomplete.Add('connectivity')
                continue
            }
            $isEndpoint = ([string]$checkId.Value).StartsWith($script:EndpointPrefix, $script:Ordinal) -and -not [string]::Equals([string]$checkId.Value, $script:GatewaySetCheck, $script:Ordinal)
            if ($isEndpoint -and [string]::Equals($checkState, 'fail', $script:Ordinal)) { $blocked++ }
        }
    }

    # backup
    $backup = Get-ReportSection -Report $Report -Name 'backup'
    $mars = Get-ReportSection -Report $backup -Name 'mars'
    $registered = $null
    $registeredMember = Get-ReportMember -InputObject $mars -Name 'registered'
    if ($registeredMember.Found -and $registeredMember.Value -is [bool]) { $registered = [bool]$registeredMember.Value }
    if ($null -eq $registered) { [void]$state.Incomplete.Add('backup') }

    # defender
    $defender = Get-ReportSection -Report $Report -Name 'defender'
    $defenderState = Get-Word -Section $defender -Name 'state' -Allowed $script:DefenderState
    if ($null -eq $defenderState) { [void]$state.Incomplete.Add('defender') }

    # Arc, the gateway and the check of the connectivity
    if ($arcState -in @('absent', 'disconnected')) { Add-RecommendItem -State $state -Id 'arc-onboard' }
    if ($gatewayKnown -and ($blocked -gt 0 -or $option.preferGateway) -and -not $gatewayAttached) {
        Add-RecommendItem -State $state -Id 'arc-gateway-create'
        Add-RecommendItem -State $state -Id 'arc-gateway-attach'
    }
    foreach ($arcId in @('arc-onboard', 'arc-gateway-attach')) {
        if ($state.Step.Contains($arcId) -or $state.Optional.Contains($arcId)) { Add-RecommendItem -State $state -Id 'connectivity-validate'; break }
    }

    # MARS and MABS
    if ([string]::Equals([string]$hostOs, 'windows', $script:Ordinal) -and $null -ne $serverCore) {
        if ($serverCore) { [void]$state.Finding.Add('mars-server-core-unsupported') }
        elseif ($null -ne $registered -and -not $registered) { foreach ($marsId in @('mars-install', 'mars-register', 'mars-encrypt', 'mars-policy')) { Add-RecommendItem -State $state -Id $marsId } }
    }
    elseif ($hostOs -in @('linux', 'macos')) { [void]$state.Finding.Add('mars-windows-only') }
    if ($hypervisor -in @('hyper-v', 'vmware')) { Add-RecommendItem -State $state -Id 'mabs-protect' }

    # Defender
    if ([string]::Equals([string]$defenderState, 'not-enabled', $script:Ordinal)) { Add-RecommendItem -State $state -Id 'defender-review' }

    # the file sources
    $sources = Get-ReportMember -InputObject $Report -Name 'sources'
    $hasFileSource = $false
    if (-not $sources.Found -or -not (Test-ReportList -Value $sources.Value)) { [void]$state.Incomplete.Add('sources') }
    else {
        foreach ($source in $sources.Value) {
            $decision = Get-SourceDecision -Source $source
            if (-not $decision.Decidable) { [void]$state.Incomplete.Add('sources'); continue }
            if ($decision.FileSource) { $hasFileSource = $true }
            if ($decision.Item.Length -gt 0) { Add-RecommendItem -State $state -Id $decision.Item }
            if ($decision.Finding.Length -gt 0) { [void]$state.Finding.Add($decision.Finding) }
        }
    }
    if ($hasFileSource) { Add-RecommendItem -State $state -Id 'storage-mover-preview-sources' }

    # the discovery limits
    $limits = Get-ReportMember -InputObject $Report -Name 'limits'
    if (-not $limits.Found -or -not (Test-ReportList -Value $limits.Value)) { [void]$state.Incomplete.Add('limits') }
    else {
        foreach ($limit in $limits.Value) {
            $limitId = Get-Word -Section $limit -Name 'id' -Allowed $script:LimitId
            if ($null -eq $limitId) { [void]$state.Incomplete.Add('limits'); continue }
            [void]$state.Finding.Add($limitId)
            if ([string]::Equals($limitId, 'arc-sql-not-vaulted', $script:Ordinal)) { Add-RecommendItem -State $state -Id 'arc-sql-backup' }
        }
    }
    if ($state.Incomplete.Count -gt 0) { [void]$state.Finding.Add('discovery-incomplete') }

    $steps = [System.Collections.Generic.List[object]]::new()
    $optional = [System.Collections.Generic.List[object]]::new()
    foreach ($id in $script:ItemOrder) {
        if ($state.Step.Contains($id)) { $steps.Add((New-RecommendItem -Id $id)) }
        elseif ($state.Optional.Contains($id)) { $optional.Add((New-RecommendItem -Id $id)) }
    }
    $findings = [System.Collections.Generic.List[object]]::new()
    foreach ($id in $script:FindingOrder) {
        if (-not $state.Finding.Contains($id)) { continue }
        $findings.Add((New-RecommendFinding -Id $id -Section @($script:SectionName | Where-Object { $state.Incomplete.Contains($_) })))
    }
    [pscustomobject][ordered]@{
        tier            = 'A'
        partnerRequired = $false
        steps           = [object[]]$steps.ToArray()
        optional        = [object[]]$optional.ToArray()
        findings        = [object[]]$findings.ToArray()
    }
}

function Test-WordIn {
    <#
    .SYNOPSIS
        Whether a text is exactly one of the words of a list: an ordinal compare, so another letter case and an invisible character are no match (-cin and -ccontains follow the culture).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string[]]$List)

    $Value -is [string] -and [array]::IndexOf($List, $Value) -ge 0
}

function Get-SafePath {
    <#
    .SYNOPSIS
        The path of a member for a problem line: a member that this module defines shows by name, any other member as a star, so that no word of the input is repeated.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Parent, [Parameter(Mandatory)][string]$Name)

    $known = [string[]]@('tier', 'partnerRequired', 'steps', 'optional', 'findings', 'id', 'kind', 'runsOn', 'why', 'prerequisite', 'maturity', 'severity', 'title', 'remediation', 'sections')
    $shown = if (Test-WordIn -Value $Name -List $known) { $Name } else { '*' }
    "$Parent.$shown"
}

function Get-MemberEntry {
    <#
    .SYNOPSIS
        The members of a dictionary or an object as { Name, Value }, or nothing for any other value.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [System.Collections.IDictionary]) { foreach ($entry in $Value.GetEnumerator()) { [pscustomobject]@{ Name = [string]$entry.Key; Value = $entry.Value } } }
    elseif ($Value -is [System.Management.Automation.PSCustomObject]) { foreach ($property in $Value.PSObject.Properties) { [pscustomobject]@{ Name = $property.Name; Value = $property.Value } } }
}

function Test-RecommendationTree {
    <#
    .SYNOPSIS
        Walks a value to a depth of 12 and records, in $Walk, the paths that hold a member that must not be there (a partner key, a member named required), every text, and a depth overflow.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][int]$Depth,
        [Parameter(Mandatory)][pscustomobject]$Walk
    )

    if ($null -eq $Value) { return }
    if ($Depth -gt 12) { $Walk.TooDeep = $true; return }
    if ($Value -is [string]) { $Walk.Text.Add($Value); return }
    if ($Value -is [System.ValueType]) { return }
    if (Test-ReportObject -Value $Value) {
        foreach ($entry in @(Get-MemberEntry -Value $Value)) {
            $Walk.Text.Add($entry.Name)
            $childPath = Get-SafePath -Parent $Path -Name $entry.Name
            $isRoot = [string]::Equals($Path, '$', $script:Ordinal)
            if ([regex]::IsMatch($entry.Name, 'partner', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) -and -not ($isRoot -and [string]::Equals($entry.Name, 'partnerRequired', $script:Ordinal))) {
                $Walk.Partner.Add($childPath)
            }
            if ([string]::Equals($entry.Name, 'required', [System.StringComparison]::OrdinalIgnoreCase)) { $Walk.Required.Add($childPath) }
            Test-RecommendationTree -Value $entry.Value -Path $childPath -Depth ($Depth + 1) -Walk $Walk
        }
        return
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $index = 0
        foreach ($item in $Value) { Test-RecommendationTree -Value $item -Path ('{0}[{1}]' -f $Path, $index) -Depth ($Depth + 1) -Walk $Walk; $index++ }
    }
}

function Test-ItemList {
    <#
    .SYNOPSIS
        The problems of one list of steps or optional items: the members, the words, the order and the ids that may stand in this list.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$List,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][bool]$IsSteps,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$Seen
    )

    if (-not (Test-ReportList -Value $List)) { $Problem.Add("$Name is not a list"); return }
    $position = -1
    $index = 0
    foreach ($item in $List) {
        $place = '{0}[{1}]' -f $Name, $index
        $index++
        if (-not (Test-ReportObject -Value $item)) { $Problem.Add("$place is not an object"); continue }
        $names = [string[]]@(Get-MemberEntry -Value $item | ForEach-Object { $_.Name })
        $expected = [string[]]@('id', 'kind', 'runsOn', 'why', 'prerequisite', 'maturity')
        foreach ($member in $expected) { if (-not (Test-WordIn -Value $member -List $names)) { $Problem.Add("$place has no member $member") } }
        if (@($names | Where-Object { -not (Test-WordIn -Value $_ -List $expected) }).Count -gt 0) { $Problem.Add("$place has a member that is not allowed") }
        $id = (Get-ReportMember -InputObject $item -Name 'id').Value
        $idKnown = $false
        if ($id -is [string]) { $idKnown = if ($IsSteps) { $script:StepId.Contains($id) } else { Test-WordIn -Value $id -List $script:ItemOrder } }
        if (-not $idKnown) { $Problem.Add("$place.id is not the id of an item that may stand in $Name") }
        else {
            if (-not $Seen.Add([string]$id)) { $Problem.Add("$place.id repeats an id") }
            $order = [array]::IndexOf($script:ItemOrder, [string]$id)
            if ($order -le $position) { $Problem.Add("$place is out of the order of the rules") }
            $position = $order
        }
        foreach ($pair in @(@('kind', $script:ItemKind), @('runsOn', $script:ItemRunsOn), @('maturity', $script:ItemMaturity))) {
            $value = (Get-ReportMember -InputObject $item -Name $pair[0]).Value
            if ($value -isnot [string] -or -not $pair[1].Contains($value)) { $Problem.Add("$place.$($pair[0]) is not one of its words") }
        }
        foreach ($text in @('why', 'prerequisite')) {
            $value = (Get-ReportMember -InputObject $item -Name $text).Value
            if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { $Problem.Add("$place.$text is empty") }
        }
        $maturity = (Get-ReportMember -InputObject $item -Name 'maturity').Value
        if ($IsSteps -and $maturity -is [string] -and -not [string]::Equals($maturity, 'ga', $script:Ordinal)) { $Problem.Add("$place is a preview item in steps") }
        if ($idKnown -and $script:PreviewId.Contains([string]$id) -and -not [string]::Equals([string]$maturity, 'preview', $script:Ordinal)) { $Problem.Add("$place is a preview item that is not labelled preview") }
    }
}

function Test-ConnectRecommendation {
    <#
    .SYNOPSIS
        Whether a recommendation obeys the rules of Tier A: { valid, problems[] }. It never throws, and no problem line holds a word of its input.

    .DESCRIPTION
        The members are exactly tier, partnerRequired, steps, optional and findings; the tier is A and partnerRequired is false; no member anywhere is a partner key or is named
        required; steps[] holds the ga steps of the plan and nothing else, in the order of the rules; every item has the members, the words and the order of the plan; a preview
        item is labelled preview and stands only in optional[]; the findings have the members of a finding; nothing in it is secret-shaped (Test-ConnectSecretFree); and, when
        -DenyTerm is given, no member name and no text holds one of the terms, in any letter case (a problem names the number of the term and never the term).

    .PARAMETER Recommendation
        The value to check; anything that is not an object is a problem.

    .PARAMETER DenyTerm
        Words that no member name and no text may hold, for example the third-party product names of tests/hybrid-connect/fixtures/recommend/deny-terms.txt.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object]$Recommendation,
        [AllowNull()][string[]]$DenyTerm = @()
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    try {
        if (-not (Test-ReportObject -Value $Recommendation)) { $problems.Add('the recommendation is not an object') }
        else {
            $names = [string[]]@(Get-MemberEntry -Value $Recommendation | ForEach-Object { $_.Name })
            $expected = [string[]]@('tier', 'partnerRequired', 'steps', 'optional', 'findings')
            foreach ($member in $expected) { if (-not (Test-WordIn -Value $member -List $names)) { $problems.Add("the member $member is missing") } }
            if (@($names | Where-Object { -not (Test-WordIn -Value $_ -List $expected) }).Count -gt 0) { $problems.Add('the recommendation has a member that is not allowed') }

            $walk = [pscustomobject]@{ Text = [System.Collections.Generic.List[string]]::new(); Partner = [System.Collections.Generic.List[string]]::new(); Required = [System.Collections.Generic.List[string]]::new(); TooDeep = $false }
            Test-RecommendationTree -Value $Recommendation -Path '$' -Depth 0 -Walk $walk
            foreach ($path in $walk.Partner) { $problems.Add("a partner member is present at $path") }
            foreach ($path in $walk.Required) { $problems.Add("a member named required is present at $path") }
            if ($walk.TooDeep) { $problems.Add('the recommendation is nested too deep') }

            $tier = (Get-ReportMember -InputObject $Recommendation -Name 'tier').Value
            if ($tier -isnot [string] -or -not [string]::Equals($tier, 'A', $script:Ordinal)) { $problems.Add('the tier is not A') }
            $partner = Get-ReportMember -InputObject $Recommendation -Name 'partnerRequired'
            if (-not $partner.Found -or $partner.Value -isnot [bool] -or $partner.Value) { $problems.Add('partnerRequired is not false') }

            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            Test-ItemList -List (Get-ReportMember -InputObject $Recommendation -Name 'steps').Value -Name 'steps' -IsSteps $true -Problem $problems -Seen $seen
            Test-ItemList -List (Get-ReportMember -InputObject $Recommendation -Name 'optional').Value -Name 'optional' -IsSteps $false -Problem $problems -Seen $seen

            $findings = (Get-ReportMember -InputObject $Recommendation -Name 'findings').Value
            if (-not (Test-ReportList -Value $findings)) { $problems.Add('findings is not a list') }
            else {
                $index = 0
                $findingSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                foreach ($finding in $findings) {
                    $place = 'findings[{0}]' -f $index
                    $index++
                    if (-not (Test-ReportObject -Value $finding)) { $problems.Add("$place is not an object"); continue }
                    $id = (Get-ReportMember -InputObject $finding -Name 'id').Value
                    $isIncomplete = $id -is [string] -and [string]::Equals($id, 'discovery-incomplete', $script:Ordinal)
                    $findingNames = [string[]]@(Get-MemberEntry -Value $finding | ForEach-Object { $_.Name })
                    $findingExpected = [string[]]@('id', 'severity', 'title', 'remediation')
                    if ($isIncomplete) { $findingExpected += 'sections' }
                    foreach ($member in $findingExpected) { if (-not (Test-WordIn -Value $member -List $findingNames)) { $problems.Add("$place has no member $member") } }
                    if (@($findingNames | Where-Object { -not (Test-WordIn -Value $_ -List $findingExpected) }).Count -gt 0) { $problems.Add("$place has a member that is not allowed") }
                    if (-not (Test-WordIn -Value $id -List $script:FindingOrder)) { $problems.Add("$place.id is not the id of a finding") }
                    elseif (-not $findingSeen.Add($id)) { $problems.Add("$place.id repeats an id") }
                    $severity = (Get-ReportMember -InputObject $finding -Name 'severity').Value
                    if ($severity -isnot [string] -or -not $script:Severity.Contains($severity)) { $problems.Add("$place.severity is not one of its words") }
                    foreach ($text in @('title', 'remediation')) {
                        $value = (Get-ReportMember -InputObject $finding -Name $text).Value
                        if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { $problems.Add("$place.$text is empty") }
                    }
                    if ($isIncomplete) {
                        $sections = (Get-ReportMember -InputObject $finding -Name 'sections').Value
                        if (-not (Test-ReportList -Value $sections) -or @($sections | Where-Object { -not (Test-WordIn -Value $_ -List $script:SectionName) }).Count -gt 0) { $problems.Add("$place.sections is not a list of section names") }
                    }
                }
            }

            $secret = Test-ConnectSecretFree -InputObject $Recommendation
            if (-not $secret.clean) { $problems.Add('the recommendation holds a secret-shaped value (' + ((@($secret.findings | ForEach-Object { $_.kind } | Sort-Object -Unique)) -join ', ') + ')') }

            $term = @($DenyTerm | Where-Object { -not [string]::IsNullOrEmpty($_) })
            for ($number = 0; $number -lt $term.Count; $number++) {
                foreach ($text in $walk.Text) {
                    if ($text.IndexOf($term[$number], [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $problems.Add("the recommendation holds the deny-list term number $($number + 1)"); break }
                }
            }
        }
    }
    catch {
        $problems.Add('the recommendation could not be checked')
    }
    [pscustomobject][ordered]@{ valid = ($problems.Count -eq 0); problems = [string[]]$problems.ToArray() }
}

function Read-ConnectRecommendReport {
    <#
    .SYNOPSIS
        Reads the discovery report that options.reportPath names: a validated path, a file of at most 1 MiB, JSON, an object, and free of secrets.

    .DESCRIPTION
        Every failure is a typed error with a fixed message that names nothing of the input; the closed reason is in Exception.Data['Reason']: not-set, bad-path, not-found,
        too-large, not-json, not-object (ConnectConfigError) and secret (ConnectSecretError). The path must be fully qualified, without a dot segment, a network or a device
        prefix, a control or invisible character, and at most 1,024 characters. Nothing is written, and the file is read once.

    .PARAMETER Path
        The path of the report file.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { throw (New-ReportError -Reason 'not-set' -Message 'No report path is given.') }
    $segments = $Path -split '[\\/]'
    if ($Path.Length -gt $script:MaxPathLength -or [regex]::IsMatch($Path, '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') -or $Path.StartsWith('\\', $script:Ordinal) -or $Path.StartsWith('//', $script:Ordinal) -or
        -not [System.IO.Path]::IsPathFullyQualified($Path) -or $segments -contains '..' -or $segments -contains '.') {
        throw (New-ReportError -Reason 'bad-path' -Message 'The report path is not a usable path.')
    }
    if (-not [System.IO.File]::Exists($Path)) { throw (New-ReportError -Reason 'not-found' -Message 'The report file does not exist.') }
    if ([System.IO.FileInfo]::new($Path).Length -gt $script:MaxReportBytes) { throw (New-ReportError -Reason 'too-large' -Message 'The report file is larger than the limit.') }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -gt $script:MaxReportBytes) { throw (New-ReportError -Reason 'too-large' -Message 'The report file is larger than the limit.') }
    $skip = if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { 3 } else { 0 }
    $text = $null
    try { $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes, $skip, $bytes.Length - $skip) }
    catch { throw (New-ReportError -Reason 'not-json' -Message 'The report file is not JSON.') }
    if ([string]::IsNullOrWhiteSpace($text)) { throw (New-ReportError -Reason 'not-json' -Message 'The report file is not JSON.') }
    try { $parsed = ConvertFrom-Json -InputObject $text -Depth 16 -NoEnumerate -ErrorAction Stop }
    catch { throw (New-ReportError -Reason 'not-json' -Message 'The report file is not JSON.') }
    if ($parsed -isnot [System.Management.Automation.PSCustomObject]) { throw (New-ReportError -Reason 'not-object' -Message 'The report file does not hold a JSON object.') }
    if (-not (Test-ConnectSecretFree -InputObject $parsed).clean) { throw (New-ReportError -Reason 'secret' -Message 'The report holds a secret-shaped value.' -Id 'ConnectSecretError') }
    $parsed
}

Export-ModuleMember -Function Get-ConnectRecommendation, Test-ConnectRecommendation, Read-ConnectRecommendReport
