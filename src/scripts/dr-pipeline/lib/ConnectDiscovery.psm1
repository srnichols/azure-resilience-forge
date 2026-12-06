#Requires -Version 7.4

<#
.SYNOPSIS
    The discovery engine of Forge Connect Tier A: read-only discovery of ONE machine, as a ConnectDiscoveryReport 2.0.

.DESCRIPTION
    Two halves and a merge, each behind functions that a test replaces:

      Invoke-ConnectHostProbe        the host half: OS, role, hypervisor, Arc agent state, endpoint checks, MARS, MABS, Defender and the sources that the host can ingest from
      Invoke-ConnectAzureProbe       the Azure half of one machine (-MachineResourceId): Arc machine and extensions, provider registrations, Defender plan, vault
                                     protection, circuits and connections, Azure Local, SCVMM and Arc SQL, through Invoke-ScanAzRest and Invoke-ScanAzGraph only (GET and Resource Graph)
      Merge-ConnectDiscoveryReport   the report: the two halves overlaid, the coverage worked out from the checks (host alone: partial, customer-config; both: complete unless a check
                                     is unavailable)

    and the helpers of the callers: Invoke-ConnectDiscovery (the standalone entry used by Get-ForgeHostDiscovery.ps1), Read-ConnectHostReport (the
    one way that the stage module takes a host half: validated, bounded and clean for Test-ConnectSecretFree), Test-ConnectDiscoveryReport (the schema verdict),
    Get-ConnectDiscoveryFinding (one finding for each failed or unavailable check and for each limit) and Test-ConnectMachineResourceId (whether a text is the resource id of an Azure
    Arc-enabled server: the stage module asks it before it reads Azure).

    Read-only: every call to Azure is a GET or a Resource Graph query, and every host call is a read verb (Get-, Test-, Import-Module of the agent's own module) or azcmagent show and
    azcmagent check. A probe that throws becomes a check unavailable(engine-error) and never an exception; what a probe cannot read is null and never a confident false.

    Every value in a report goes through a bounded, secret-free conversion, and the host half never copies the answer of a tool: it reads named members. Member names, Resource
    Graph table names, MABS service names and the MARS module shape are kept behind constants so a documented caller change can be reviewed in one place.

    A typed error is a terminating ErrorRecord whose FullyQualifiedErrorId is its name, thrown with throw, with a fixed message that holds no id, host name, path or secret.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')
Import-Module (Join-Path $PSScriptRoot 'ConnectCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageOrchestrator.psm1')

$script:Ordinal = [System.StringComparison]::Ordinal
$script:CaseSensitive = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:CaseInsensitive = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase

$script:SchemaFile = Join-Path $PSScriptRoot '..' 'schema' 'connect-discovery-report.schema.json'
$script:ReportSchemaVersion = '2.0.0'
$script:HostReportMaxBytes = 262144
$script:TextMax = 200
$script:SourceMax = 500
$script:CheckMax = 200

# The same shape as the resourceId of the schema; a test keeps the two equal.
$script:ResourceIdPattern = '^/subscriptions/[A-Za-z0-9-]{1,64}/resourceGroups/[A-Za-z0-9._()-]{1,90}/providers/[A-Za-z0-9.]{1,100}/[A-Za-z0-9._/-]{1,600}(?![\s\S])'
$script:ResourceIdRegex = [regex]::new($script:ResourceIdPattern, $script:CaseSensitive)
$script:MachineIdRegex = [regex]::new('^/subscriptions/(?<subscription>[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})/resourceGroups/(?<group>[A-Za-z0-9._()-]{1,90})/providers/Microsoft\.HybridCompute/machines/(?<name>[A-Za-z0-9][A-Za-z0-9._-]{0,253})(?![\s\S])', $script:CaseInsensitive)
$script:TokenRegex = [regex]::new('^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])', $script:CaseSensitive)
$script:ArchitectureRegex = [regex]::new('^[a-z0-9][a-z0-9_-]{0,15}(?![\s\S])', $script:CaseSensitive)
$script:DotsOnly = [regex]::new('^\.+(?![\s\S])', $script:CaseSensitive)

# The azcmagent parser reads only explicit member names; a member that is absent stays unknown.
$script:ArcShowStatusMember = 'status'
$script:ArcShowResourceIdMember = @('resourceId')
$script:ArcShowAgentVersionMember = @('agentVersion')
# azcmagent check rows are read from a JSON list (or an object that holds one) using the first member found below.
# A row that cannot be read is unavailable(engine-error), never a pass.
$script:CheckListMember = @('results', 'checks', 'endpoints')
$script:CheckEndpointMember = @('endpoint', 'url', 'address', 'name')
$script:CheckReachableMember = @('reachable', 'isReachable', 'success')
$script:CheckGatewayMember = @('usedGateway', 'viaGateway', 'gateway')
# Members read from an Arc machine's properties. A missing member stays unknown.
$script:ArcMachineStatusMember = 'status'
$script:ArcMachineAgentVersionMember = 'agentVersion'
$script:ArcMachineGatewayMember = @('gatewayResourceId')
$script:AbsentServiceCode = @('ResourceNotFound', 'ResourceGroupNotFound', 'NoRegisteredProviderFound', 'MissingSubscriptionRegistration')
$script:MarsServiceName = 'obengine'
$script:MarsModulePath = 'C:\Program Files\Microsoft Azure Recovery Services Agent\bin\Modules\MSOnlineBackup'
# Recognized MABS service names. A hit of the dedicated server service proves a server; other listed
# services can also exist on a MARS-only host or a protected machine, and a miss proves nothing.
$script:MabsDocumentedService = @('MSDPM', 'Microsoft Azure Recovery Services', 'SQL Agent', 'OBEngine', 'DPM Agent Coordinator', 'DPMRA')
$script:MabsServerService = @('MSDPM')
$script:DefenderService = 'Sense'
$script:DefenderPlanName = 'VirtualMachines'
# Recognized Defender for Endpoint extension names.
$script:DefenderExtensionName = @('MDE.Windows', 'MDE.Linux')
$script:VirtualMarker = @('QEMU', 'KVM', 'Xen', 'VirtualBox', 'innotek', 'Parallels', 'Bochs', 'Google Compute Engine', 'Amazon EC2', 'OpenStack', 'Nutanix', 'Red Hat')
$script:ProviderNamespace = @('Microsoft.HybridCompute', 'Microsoft.RecoveryServices', 'Microsoft.Security', 'Microsoft.AzureStackHCI', 'Microsoft.SCVMM', 'Microsoft.AzureArcData', 'Microsoft.Network')
# Resource Graph projection for Recovery Services protected items and the member names used to match one machine.
$script:VaultItemQuery = "recoveryservicesresources | where type =~ 'microsoft.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems' | where tostring(properties.backupManagementType) =~ 'MAB' | project id, name, friendlyName = tostring(properties.friendlyName), containerName = tostring(properties.containerName), lastBackupTime = tostring(properties.lastBackupTime)"
$script:ScvmmArcSqlQuery = "resources | where type in~ ('microsoft.scvmm/vmmservers', 'microsoft.azurearcdata/sqlserverinstances') | summarize count() by type"
$script:AzureLocalQuery = "resources | where type =~ 'microsoft.azurestackhci/clusters' | project id, name, location, tags, properties"
$script:ExpressRouteQuery = "resources | where type =~ 'microsoft.network/expressroutecircuits' | project id, name, location, tags, sku, properties"
$script:VpnQuery = "resources | where type =~ 'microsoft.network/connections' | project id, name, location, tags, properties"
$script:LimitFinding = [ordered]@{
    'scvmm-onboarding-ended' = 'Arc-enabled SCVMM accepts no new onboardings after October 2026; the path is Arc-enabled servers.'
    'arc-sql-not-vaulted'    = 'Arc SQL automated backups go to local storage or a share, not to a vault.'
    'azure-local-mabs-route' = 'No native vault-managed backup of Azure Local VMs is documented; Microsoft Azure Backup Server is the documented route.'
}

function Get-ConnectErrorRecord {
    <#
    .SYNOPSIS
        A terminating ErrorRecord whose FullyQualifiedErrorId is the given typed-error name. The message is fixed text.
    #>
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function Get-ConnectMember {
    <#
    .SYNOPSIS
        One named member of a dictionary or an object, or $null when it is absent. An array comes back whole; read it with a plain assignment and never inside @().
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-ConnectFirstMember {
    <#
    .SYNOPSIS
        The value of the first of the named members that exists and is not null, or $null.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string[]]$Name
    )

    foreach ($candidate in $Name) {
        $value = Get-ConnectMember -InputObject $InputObject -Name $candidate
        if ($null -ne $value) { return , $value }
    }
    $null
}

function ConvertTo-ConnectList {
    <#
    .SYNOPSIS
        The items of a value as an array, whatever the value is: $null is an empty list and a single item is a list of one. Read the result with a plain assignment.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return , [object[]]@() }
    if ($Value -is [string] -or $Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]) { return , [object[]]@($Value) }
    if ($Value -is [System.Collections.IEnumerable]) { return , [object[]]@($Value) }
    , [object[]]@($Value)
}

function ConvertTo-ConnectText {
    <#
    .SYNOPSIS
        A value as bounded, redacted text for a report, or $null for a value that is not text or is empty after the cleaning.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -isnot [string]) { return $null }
    $clean = (ConvertTo-ConnectBoundedText -Text $Value -MaxChars $script:TextMax).Trim()
    if ($clean.Length -eq 0) { return $null }
    $clean
}

function ConvertTo-ConnectResourceIdText {
    <#
    .SYNOPSIS
        A resource id of the shape that the schema allows, or $null for anything else.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string] -or $Value.Length -gt 600) { return $null }
    if (-not $script:ResourceIdRegex.IsMatch($Value)) { return $null }
    if (-not (Test-ConnectSecretFree -InputObject $Value).clean) { return $null }
    $Value
}

function ConvertTo-ConnectUtcText {
    <#
    .SYNOPSIS
        An instant as text in UTC to the second, as the schema writes it, or $null when it is not an instant that names its zone.

    .DESCRIPTION
        ConvertFrom-Json turns an ISO 8601 text into a [datetime] of three kinds: a value of the kind Utc is already UTC, a Local value is converted, and an Unspecified value
        carried no zone, so it is ambiguous and reads as unknown. A text is parsed with the invariant culture and must end in Z or an offset.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    $format = 'yyyy-MM-dd\THH:mm:ss\Z'
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime().ToString($format, $invariant)
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime.ToString($format, $invariant) }
    if ($Value -isnot [string] -or $Value.Length -gt 40) { return $null }
    $parsed = [datetimeoffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::None
    if (-not [regex]::IsMatch($Value, '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,7})?(Z|[+-][0-9]{2}:[0-9]{2})(?![\s\S])', $script:CaseSensitive)) { return $null }
    if (-not [datetimeoffset]::TryParse($Value, $invariant, $styles, [ref]$parsed)) { return $null }
    $parsed.UtcDateTime.ToString($format, $invariant)
}

function New-ConnectProbeCheck {
    <#
    .SYNOPSIS
        A check row through New-ConnectCheck, with a reason that is bounded and, for an unavailable check, always a token.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$State,
        [string]$Reason = ''
    )

    New-ConnectCheck -Id $Id -State $State -Reason $Reason
}

function Invoke-ConnectProbeStep {
    <#
    .SYNOPSIS
        Runs one probe and gives back its answer; a probe that throws becomes the check probe-<name> unavailable(engine-error) and the answer $null, never an exception.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Check,
        [Parameter(Mandatory)][scriptblock]$Script
    )

    try { & $Script }
    catch {
        $Check.Add((New-ConnectProbeCheck -Id "probe-$Name" -State 'unavailable' -Reason 'engine-error'))
        $null
    }
}

# ---- the host seams: each reads one thing and is replaced by a test ----

function Get-ConnectOsFact {
    <#
    .SYNOPSIS
        The operating system of the host: family, version, architecture and, on Windows, the product type, the installation type and the computer model. Read-only.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $family = $null
    if ($IsWindows) { $family = 'windows' } elseif ($IsLinux) { $family = 'linux' } elseif ($IsMacOS) { $family = 'macos' }
    $fact = [ordered]@{
        Os               = $family
        OsVersion        = [string][System.Environment]::OSVersion.Version
        Architecture     = [string][System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
        ProductType      = $null
        InstallationType = $null
        Manufacturer     = $null
        Model            = $null
    }
    if ($IsWindows) {
        $system = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $computer = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $installation = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name InstallationType -ErrorAction SilentlyContinue
        $fact.ProductType = [int]$system.ProductType
        $fact.Manufacturer = [string]$computer.Manufacturer
        $fact.Model = [string]$computer.Model
        if ($null -ne $installation) { $fact.InstallationType = [string]$installation.InstallationType }
    }
    elseif ($IsLinux) {
        $vendor = Get-Content -LiteralPath '/sys/class/dmi/id/sys_vendor' -ErrorAction SilentlyContinue
        $product = Get-Content -LiteralPath '/sys/class/dmi/id/product_name' -ErrorAction SilentlyContinue
        if ($null -ne $vendor) { $fact.Manufacturer = [string]$vendor }
        if ($null -ne $product) { $fact.Model = [string]$product }
    }
    [pscustomobject]$fact
}

function Invoke-ConnectAzcmagent {
    <#
    .SYNOPSIS
        Runs azcmagent show -j or azcmagent check --json, the only two commands of the agent that discovery uses, and returns { Found, ExitCode, Text }.

    .DESCRIPTION
        The one place that starts the vendor tool. Any other command word is ConnectConfigError before anything is looked up, so no other azcmagent command can be run through here.
        Standard output only; the text is cut to 256 KiB. A host without the agent answers Found false.

    .PARAMETER Command
        show or check, compared ordinally.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Command)

    $arguments = $null
    if ([string]::Equals($Command, 'show', $script:Ordinal)) { $arguments = [string[]]@('show', '-j') }
    elseif ([string]::Equals($Command, 'check', $script:Ordinal)) { $arguments = [string[]]@('check', '--json') }
    else { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'Discovery runs azcmagent show and azcmagent check only.') }

    $tool = Get-Command -Name 'azcmagent' -CommandType Application -ErrorAction SilentlyContinue
    if ($null -eq $tool) { return [pscustomobject][ordered]@{ Found = $false; ExitCode = $null; Text = '' } }
    $text = [string]((& $tool.Source @arguments 2>$null) -join "`n")
    $exit = $LASTEXITCODE
    if ($text.Length -gt $script:HostReportMaxBytes) { $text = $text.Substring(0, $script:HostReportMaxBytes) }
    [pscustomobject][ordered]@{ Found = $true; ExitCode = $exit; Text = $text }
}

function Get-ConnectServiceFact {
    <#
    .SYNOPSIS
        The Windows services whose name or display name is one of the given words: { Name, DisplayName, Status }. Nothing on a host that is not Windows.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string[]]$Name)

    if (-not $IsWindows) { return }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($word in $Name) {
        $found = @(Get-Service -Name $word -ErrorAction SilentlyContinue) + @(Get-Service -DisplayName $word -ErrorAction SilentlyContinue)
        foreach ($service in $found) {
            if ($seen.Add([string]$service.Name)) { [pscustomobject][ordered]@{ Name = [string]$service.Name; DisplayName = [string]$service.DisplayName; Status = [string]$service.Status } }
        }
    }
}

function Get-ConnectServiceFileVersion {
    <#
    .SYNOPSIS
        The file version of the program of a Windows service, or $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)

    if (-not $IsWindows) { return $null }
    $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($Name.Replace("'", "''"))'" -ErrorAction SilentlyContinue
    if ($null -eq $service) { return $null }
    $path = [regex]::Match([string]$service.PathName, '^"?(?<path>[^"]+?\.exe)"?').Groups['path'].Value
    if ($path.Length -eq 0 -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $version = (Get-Item -LiteralPath $path).VersionInfo.FileVersion
    if ($null -eq $version) { return $null }
    [string]$version
}

function Get-ConnectMarsFact {
    <#
    .SYNOPSIS
        The MARS agent of the host: whether its service exists, its version and, when its own module answers, whether a backup policy is set and when the last job ran. Read-only.

    .DESCRIPTION
        The probe loads the agent module from its documented folder, reads the policy and the last job with read cmdlets,
        and leaves every answer that cannot be established as unknown ($null).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $fact = [ordered]@{ ServiceFound = $false; AgentVersion = $null; Registered = $null; LastBackupUtc = $null }
    if (-not $IsWindows) { return [pscustomobject]$fact }
    $service = @(Get-ConnectServiceFact -Name $script:MarsServiceName)
    if ($service.Count -eq 0) { return [pscustomobject]$fact }
    $fact.ServiceFound = $true
    $fact.AgentVersion = Get-ConnectServiceFileVersion -Name ([string]$service[0].Name)
    if (Test-Path -LiteralPath $script:MarsModulePath) {
        try {
            Import-Module -Name $script:MarsModulePath -ErrorAction Stop
            $policy = Get-OBPolicy -ErrorAction Stop
            if ($null -ne $policy) { $fact.Registered = $true }
            $job = @(Get-OBJob -Previous 1 -ErrorAction Stop | Select-Object -First 1)
            if ($job.Count -gt 0) { $fact.LastBackupUtc = Get-ConnectMember -InputObject (Get-ConnectMember -InputObject $job[0] -Name 'JobStatus') -Name 'StartTime' }
        }
        catch { $fact.Registered = $null }
    }
    [pscustomobject]$fact
}

function Get-ConnectMabsFact {
    <#
    .SYNOPSIS
        The services of a MABS server on the host: { ServerServiceFound, AgentVersion }. A hit of the dedicated server service proves a server; a miss proves nothing.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $hit = @(Get-ConnectServiceFact -Name $script:MabsDocumentedService | Where-Object {
            $serviceName = [string]$_.Name
            @($script:MabsServerService | Where-Object { [string]::Equals($_, $serviceName, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
        })
    $version = $null
    if ($hit.Count -gt 0) { $version = Get-ConnectServiceFileVersion -Name ([string]$hit[0].Name) }
    [pscustomobject][ordered]@{ ServerServiceFound = ($hit.Count -gt 0); AgentVersion = $version }
}

function Get-ConnectDefenderFact {
    <#
    .SYNOPSIS
        The Defender for Endpoint sensor of the host: { Found, Running }. On Windows the service Sense; elsewhere the command mdatp, whose presence is all that is read.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    if ($IsWindows) {
        $service = @(Get-ConnectServiceFact -Name $script:DefenderService)
        $running = $false
        if ($service.Count -gt 0) { $running = [string]::Equals([string]$service[0].Status, 'Running', $script:Ordinal) }
        return [pscustomobject][ordered]@{ Found = ($service.Count -gt 0); Running = $running }
    }
    $tool = Get-Command -Name 'mdatp' -CommandType Application -ErrorAction SilentlyContinue
    [pscustomobject][ordered]@{ Found = ($null -ne $tool); Running = ($null -ne $tool) }
}

function Get-ConnectSourceFact {
    <#
    .SYNOPSIS
        What the host can ingest from: its fixed volumes, its SMB shares and NFS exports, and the SMB protocols that the server has switched on. Windows only; read-only.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $volume = @()
    $share = @()
    $export = @()
    $smb = $null
    if ($IsWindows) {
        if ($null -ne (Get-Command -Name 'Get-Volume' -ErrorAction SilentlyContinue)) {
            $volume = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and [string]$_.DriveType -ceq 'Fixed' } | ForEach-Object { [pscustomobject][ordered]@{ Name = "$($_.DriveLetter):"; FileSystem = [string]$_.FileSystemType } })
        }
        if ($null -ne (Get-Command -Name 'Get-SmbShare' -ErrorAction SilentlyContinue)) {
            $share = @(Get-SmbShare -ErrorAction SilentlyContinue | Where-Object { -not $_.Special } | ForEach-Object { [pscustomobject][ordered]@{ Name = [string]$_.Name } })
        }
        if ($null -ne (Get-Command -Name 'Get-SmbServerConfiguration' -ErrorAction SilentlyContinue)) {
            $configuration = Get-SmbServerConfiguration -ErrorAction SilentlyContinue
            if ($null -ne $configuration) { $smb = [pscustomobject][ordered]@{ Smb1 = [bool]$configuration.EnableSMB1Protocol; Smb2 = [bool]$configuration.EnableSMB2Protocol } }
        }
        if ($null -ne (Get-Command -Name 'Get-NfsShare' -ErrorAction SilentlyContinue)) {
            $export = @(Get-NfsShare -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject][ordered]@{ Name = [string]$_.Name } })
        }
    }
    [pscustomobject][ordered]@{ Volumes = $volume; SmbShares = $share; NfsShares = $export; Smb = $smb }
}

# ---- the host half ----

function ConvertTo-ConnectHostMember {
    <#
    .SYNOPSIS
        The host member of the report from the operating system facts: family, version, architecture, role, hypervisor and Server Core.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([AllowNull()][object]$Fact)

    $member = [ordered]@{ os = $null; osVersion = $null; architecture = $null; role = $null; hypervisor = $null; isServerCore = $null }
    if ($null -eq $Fact) { return $member }
    $family = [string](Get-ConnectMember -InputObject $Fact -Name 'Os')
    if ($family -cin @('windows', 'linux', 'macos')) { $member.os = $family }
    $member.osVersion = ConvertTo-ConnectText -Value (Get-ConnectMember -InputObject $Fact -Name 'OsVersion')
    $architecture = (Get-ConnectMember -InputObject $Fact -Name 'Architecture')
    if ($architecture -is [string]) {
        $lower = $architecture.ToLowerInvariant()
        if ($script:ArchitectureRegex.IsMatch($lower)) { $member.architecture = $lower }
    }
    if ($member.os -ceq 'windows') {
        $productType = Get-ConnectMember -InputObject $Fact -Name 'ProductType'
        $member.role = 'unknown'
        if ($productType -is [int] -or $productType -is [long]) {
            if ($productType -eq 1) { $member.role = 'workstation' } elseif ($productType -eq 2) { $member.role = 'domain-controller' } elseif ($productType -eq 3) { $member.role = 'server' }
        }
        $installation = Get-ConnectMember -InputObject $Fact -Name 'InstallationType'
        if ($installation -is [string]) { $member.isServerCore = [string]::Equals($installation, 'Server Core', $script:Ordinal) }
    }
    elseif ($null -ne $member.os) { $member.role = 'unknown' }
    $manufacturer = Get-ConnectMember -InputObject $Fact -Name 'Manufacturer'
    $model = Get-ConnectMember -InputObject $Fact -Name 'Model'
    if ($manufacturer -is [string] -or $model -is [string]) {
        $both = ([string]$manufacturer + ' ' + [string]$model)
        $member.hypervisor = 'none'
        if ($both.IndexOf('VMware', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $member.hypervisor = 'vmware' }
        elseif ($both.IndexOf('Microsoft', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -and $both.IndexOf('Virtual', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $member.hypervisor = 'hyper-v' }
        else {
            foreach ($marker in $script:VirtualMarker) {
                if ($both.IndexOf($marker, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $member.hypervisor = 'unknown'; break }
            }
        }
    }
    $member
}

function ConvertTo-ConnectEndpointSlug {
    <#
    .SYNOPSIS
        The name of an endpoint as the tail of a check id: lower case letters and digits, the other runs a single hyphen, at most 60 characters; $null when nothing is left.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string]) { return $null }
    $text = $Value
    $schemeEnd = $text.IndexOf('://', $script:Ordinal)
    if ($schemeEnd -ge 0) { $text = $text.Substring($schemeEnd + 3) }
    $slug = [regex]::Replace($text.ToLowerInvariant(), '[^a-z0-9]+', '-', $script:CaseSensitive).Trim('-')
    if ($slug.Length -gt 60) { $slug = $slug.Substring(0, 60).Trim('-') }
    if ($slug.Length -eq 0) { return $null }
    $slug
}

function ConvertTo-ConnectBoolean {
    <#
    .SYNOPSIS
        A reachable flag as a boolean: a boolean, or the text true or false in any letter case; $null for anything else.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [bool]) { return $Value }
    if ($Value -is [string]) {
        if ([string]::Equals($Value, 'true', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ([string]::Equals($Value, 'false', [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    $null
}

function ConvertTo-ConnectEndpointCheck {
    <#
    .SYNOPSIS
        The checks of the text that azcmagent check printed: one endpoint-<name> for each endpoint and endpoint-gateway-set for the gateway set. A text that cannot be read is one check
        probe-connectivity unavailable(engine-error), and no row is ever a pass unless it says that it is reachable.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    $unreadable = @(New-ConnectProbeCheck -Id 'probe-connectivity' -State 'unavailable' -Reason 'engine-error')
    if ([string]::IsNullOrWhiteSpace($Text)) { return , $unreadable }
    $document = $null
    try { $document = $Text | ConvertFrom-Json -Depth 20 -NoEnumerate }
    catch { return , $unreadable }
    $rows = $document
    if ($document -isnot [System.Collections.IEnumerable] -or $document -is [string]) {
        $rows = Get-ConnectFirstMember -InputObject $document -Name $script:CheckListMember
    }
    $list = ConvertTo-ConnectList -Value $rows
    if ($list.Count -eq 0) { return , $unreadable }

    $checks = [System.Collections.Generic.List[object]]::new()
    $used = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $gatewayRows = 0
    $gatewayBlocked = 0
    $gatewayUnknown = 0
    foreach ($row in $list) {
        $slug = ConvertTo-ConnectEndpointSlug -Value (Get-ConnectFirstMember -InputObject $row -Name $script:CheckEndpointMember)
        if ($null -eq $slug) { $checks.Add((New-ConnectProbeCheck -Id 'probe-connectivity' -State 'unavailable' -Reason 'engine-error')); continue }
        $id = "endpoint-$slug"
        $suffix = 2
        while (-not $used.Add($id)) { $id = "endpoint-$slug-$suffix"; $suffix++ }
        $reachable = ConvertTo-ConnectBoolean -Value (Get-ConnectFirstMember -InputObject $row -Name $script:CheckReachableMember)
        if ($null -eq $reachable) { $checks.Add((New-ConnectProbeCheck -Id $id -State 'unavailable' -Reason 'engine-error')) }
        elseif ($reachable) { $checks.Add((New-ConnectProbeCheck -Id $id -State 'pass')) }
        else { $checks.Add((New-ConnectProbeCheck -Id $id -State 'fail' -Reason 'unreachable')) }
        $viaGateway = ConvertTo-ConnectBoolean -Value (Get-ConnectFirstMember -InputObject $row -Name $script:CheckGatewayMember)
        if ($viaGateway -eq $true) {
            $gatewayRows++
            if ($null -eq $reachable) { $gatewayUnknown++ } elseif (-not $reachable) { $gatewayBlocked++ }
        }
    }
    if ($gatewayRows -eq 0) { $checks.Add((New-ConnectProbeCheck -Id 'endpoint-gateway-set' -State 'not-applicable' -Reason 'no-gateway')) }
    elseif ($gatewayUnknown -gt 0) { $checks.Add((New-ConnectProbeCheck -Id 'endpoint-gateway-set' -State 'unavailable' -Reason 'engine-error')) }
    elseif ($gatewayBlocked -gt 0) { $checks.Add((New-ConnectProbeCheck -Id 'endpoint-gateway-set' -State 'fail' -Reason 'unreachable')) }
    else { $checks.Add((New-ConnectProbeCheck -Id 'endpoint-gateway-set' -State 'pass')) }
    , $checks.ToArray()
}

function ConvertTo-ConnectArcMember {
    <#
    .SYNOPSIS
        The arc member from the text of azcmagent show -j: state from status, agentVersion and resourceId from the members that may exist. Returns $null when the text cannot be read.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $document = $null
    try { $document = $Text | ConvertFrom-Json -Depth 20 }
    catch { return $null }
    if ($document -is [string] -or $document -is [System.Collections.IEnumerable] -or $null -eq $document) { return $null }
    $status = Get-ConnectMember -InputObject $document -Name $script:ArcShowStatusMember
    if ($status -isnot [string] -or $status.Trim().Length -eq 0) { return $null }
    $state = 'disconnected'
    if ([string]::Equals($status.Trim(), 'Connected', [System.StringComparison]::OrdinalIgnoreCase)) { $state = 'connected' }
    [ordered]@{
        state        = $state
        agentVersion = ConvertTo-ConnectText -Value (Get-ConnectFirstMember -InputObject $document -Name $script:ArcShowAgentVersionMember)
        gatewayId    = $null
        resourceId   = ConvertTo-ConnectResourceIdText -Value (Get-ConnectFirstMember -InputObject $document -Name $script:ArcShowResourceIdMember)
    }
}

function ConvertTo-ConnectSourceMember {
    <#
    .SYNOPSIS
        The sources member from the facts of the host: windows volumes, SMB shares and NFS exports, at most 500; a fact that is cut leaves a check.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [AllowNull()][object]$Fact,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Check
    )

    $sources = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Fact) { return , $sources.ToArray() }
    $smb = Get-ConnectMember -InputObject $Fact -Name 'Smb'
    $smb1Only = ($null -ne $smb) -and ((Get-ConnectMember -InputObject $smb -Name 'Smb1') -eq $true) -and ((Get-ConnectMember -InputObject $smb -Name 'Smb2') -eq $false)
    $volumes = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject $Fact -Name 'Volumes')
    foreach ($item in $volumes) {
        $name = ConvertTo-ConnectText -Value (Get-ConnectMember -InputObject $item -Name 'Name')
        if ($null -eq $name) { continue }
        $system = [string](Get-ConnectMember -InputObject $item -Name 'FileSystem')
        $mapped = 'other'
        if ([string]::Equals($system, 'NTFS', [System.StringComparison]::OrdinalIgnoreCase)) { $mapped = 'ntfs' }
        elseif ([string]::Equals($system, 'ReFS', [System.StringComparison]::OrdinalIgnoreCase)) { $mapped = 'refs' }
        elseif ([string]::Equals($system, 'FAT', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($system, 'FAT32', [System.StringComparison]::OrdinalIgnoreCase)) { $mapped = 'fat' }
        $sources.Add([ordered]@{ kind = 'windows-volume'; name = $name; fileSystem = $mapped })
    }
    $shares = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject $Fact -Name 'SmbShares')
    foreach ($item in $shares) {
        $name = ConvertTo-ConnectText -Value (Get-ConnectMember -InputObject $item -Name 'Name')
        if ($null -eq $name) { continue }
        $entry = [ordered]@{ kind = 'smb-share'; name = $name }
        if ($smb1Only) { $entry['protocol'] = 'smb1' }
        $sources.Add($entry)
    }
    $exports = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject $Fact -Name 'NfsShares')
    foreach ($item in $exports) {
        $name = ConvertTo-ConnectText -Value (Get-ConnectMember -InputObject $item -Name 'Name')
        if ($null -eq $name) { continue }
        $sources.Add([ordered]@{ kind = 'nfs-export'; name = $name })
    }
    if ($sources.Count -gt $script:SourceMax) {
        $sources.RemoveRange($script:SourceMax, $sources.Count - $script:SourceMax)
        $Check.Add((New-ConnectProbeCheck -Id 'probe-sources' -State 'unavailable' -Reason 'truncated'))
    }
    , $sources.ToArray()
}

function Invoke-ConnectHostProbe {
    <#
    .SYNOPSIS
        The host half of discovery: what this machine says about itself. Read-only, and it never throws for a probe that fails.

    .DESCRIPTION
        Every host tool, cmdlet and file read sits behind one function of this module (Get-ConnectOsFact, Invoke-ConnectAzcmagent, Get-ConnectMarsFact, Get-ConnectMabsFact,
        Get-ConnectDefenderFact, Get-ConnectSourceFact). A probe that throws becomes the check probe-<name> unavailable(engine-error) and its members stay null. Returns a half that has
        the members of the report, host, arc, connectivity, backup, defender, sources and limits, and half, state and reason that say what it is.

        arc.state is absent when the agent is not installed (the command is missing), connected or disconnected from the status of azcmagent show -j, and null when the text cannot be read.
        mabs.installed is true on a hit of a documented server service and null otherwise: a miss does not prove that there is no server, and installed stays null and is never a
        confident false. A miss is the check probe-mabs not-applicable(none-found), which lowers no coverage; a MABS probe that
        throws is the check probe-mabs unavailable(engine-error), like any probe that throws.

    .OUTPUTS
        A [pscustomobject] half.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $checks = [System.Collections.Generic.List[object]]::new()

    $osFact = Invoke-ConnectProbeStep -Name 'os' -Check $checks -Script { Get-ConnectOsFact }
    $hostMember = ConvertTo-ConnectHostMember -Fact $osFact

    $arc = [ordered]@{ state = $null; agentVersion = $null; gatewayId = $null; resourceId = $null }
    $show = Invoke-ConnectProbeStep -Name 'arc' -Check $checks -Script { Invoke-ConnectAzcmagent -Command 'show' }
    $agentFound = $false
    if ($null -ne $show) {
        if (-not [bool](Get-ConnectMember -InputObject $show -Name 'Found')) { $arc.state = 'absent' }
        else {
            $agentFound = $true
            $parsed = ConvertTo-ConnectArcMember -Text ([string](Get-ConnectMember -InputObject $show -Name 'Text'))
            if ($null -eq $parsed) { $checks.Add((New-ConnectProbeCheck -Id 'probe-arc' -State 'unavailable' -Reason 'engine-error')) }
            else { $arc = $parsed }
        }
    }

    if ($agentFound) {
        $check = Invoke-ConnectProbeStep -Name 'connectivity' -Check $checks -Script { Invoke-ConnectAzcmagent -Command 'check' }
        if ($null -ne $check) {
            $rows = ConvertTo-ConnectEndpointCheck -Text ([string](Get-ConnectMember -InputObject $check -Name 'Text'))
            foreach ($row in $rows) { $checks.Add($row) }
        }
    }

    $mars = [ordered]@{ installed = $null; version = $null; registered = $null; vaultId = $null; lastBackupAt = $null }
    $marsFact = Invoke-ConnectProbeStep -Name 'mars' -Check $checks -Script { Get-ConnectMarsFact }
    if ($null -ne $marsFact) {
        $mars.installed = [bool](Get-ConnectMember -InputObject $marsFact -Name 'ServiceFound')
        if ($mars.installed) {
            $mars.version = ConvertTo-ConnectText -Value (Get-ConnectMember -InputObject $marsFact -Name 'AgentVersion')
            $registered = Get-ConnectMember -InputObject $marsFact -Name 'Registered'
            if ($registered -is [bool]) { $mars.registered = $registered }
            $mars.lastBackupAt = ConvertTo-ConnectUtcText -Value (Get-ConnectMember -InputObject $marsFact -Name 'LastBackupUtc')
        }
    }

    $mabs = [ordered]@{ installed = $null; version = $null }
    $mabsFact = Invoke-ConnectProbeStep -Name 'mabs' -Check $checks -Script { Get-ConnectMabsFact }
    if ($null -ne $mabsFact) {
        if ([bool](Get-ConnectMember -InputObject $mabsFact -Name 'ServerServiceFound')) {
            $mabs.installed = $true
            $mabs.version = ConvertTo-ConnectText -Value (Get-ConnectMember -InputObject $mabsFact -Name 'AgentVersion')
        }
        else { $checks.Add((New-ConnectProbeCheck -Id 'probe-mabs' -State 'not-applicable' -Reason 'none-found')) }
    }

    $defender = 'unknown'
    $defenderFact = Invoke-ConnectProbeStep -Name 'defender' -Check $checks -Script { Get-ConnectDefenderFact }
    if ($null -ne $defenderFact) {
        if (-not [bool](Get-ConnectMember -InputObject $defenderFact -Name 'Found')) { $defender = 'not-enabled' }
        elseif ([bool](Get-ConnectMember -InputObject $defenderFact -Name 'Running')) { $defender = 'enabled' }
        else { $defender = 'not-enabled' }
    }

    $sourceFact = Invoke-ConnectProbeStep -Name 'sources' -Check $checks -Script { Get-ConnectSourceFact }
    $sources = ConvertTo-ConnectSourceMember -Fact $sourceFact -Check $checks

    [pscustomobject][ordered]@{
        half         = 'host'
        state        = 'read'
        reason       = ''
        host         = $hostMember
        arc          = $arc
        connectivity = [ordered]@{ checks = $checks.ToArray() }
        backup       = [ordered]@{ mars = $mars; mabs = $mabs }
        defender     = [ordered]@{ state = $defender }
        sources      = $sources
        limits       = @()
    }
}

# ---- the Azure half ----

function ConvertTo-ConnectMachineScope {
    <#
    .SYNOPSIS
        The machine that a report describes: { SubscriptionId, ResourceGroup, Name, ResourceId } from the id of an Arc-enabled server. ConnectConfigError for anything else.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][string]$MachineResourceId)

    $match = $script:MachineIdRegex.Match([string]$MachineResourceId)
    if (-not $match.Success -or $script:DotsOnly.IsMatch($match.Groups['group'].Value) -or $match.Groups['group'].Value.EndsWith('.', $script:Ordinal)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The machine resource id is not the id of an Azure Arc-enabled server.')
    }
    [pscustomobject][ordered]@{
        SubscriptionId = $match.Groups['subscription'].Value.ToLowerInvariant()
        ResourceGroup  = $match.Groups['group'].Value
        Name           = $match.Groups['name'].Value
        ResourceId     = $MachineResourceId
    }
}

function Test-ConnectMachineResourceId {
    <#
    .SYNOPSIS
        Whether a text is the id of an Arc-enabled server, for a caller that takes the id from a host that may have written anything.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Value)

    try { [void](ConvertTo-ConnectMachineScope -MachineResourceId $Value) }
    catch { return $false }
    $true
}

function Get-ConnectAzureFailure {
    <#
    .SYNOPSIS
        What a failed Azure call says, as a kind: timeout (the deadline passed), absent (the resource or its provider does not exist), denied (401 or 403) or error. Never the text of the failure.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $failure = $ErrorRecord.Exception
    if ($failure -is [ScanDeadlineExceeded]) { return 'timeout' }
    if ($failure -isnot [ScanAzRestFailed]) { return 'error' }
    $status = [string]$failure.StatusCode
    $code = [string]$failure.ServiceErrorCode
    foreach ($absent in $script:AbsentServiceCode) {
        if ([string]::Equals($code, $absent, $script:Ordinal)) { return 'absent' }
    }
    if ([string]::Equals($status, '401', $script:Ordinal) -or [string]::Equals($status, '403', $script:Ordinal)) { return 'denied' }
    'error'
}

function Get-ConnectUnavailableReason {
    <#
    .SYNOPSIS
        The reason token of an unavailable check for a kind of failure.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Kind)

    if ([string]::Equals($Kind, 'timeout', $script:Ordinal)) { return 'timeout' }
    if ([string]::Equals($Kind, 'denied', $script:Ordinal)) { return 'role' }
    'engine-error'
}

function ConvertTo-ConnectProviderCheck {
    <#
    .SYNOPSIS
        The check of one provider from the answer of its read: pass for Registered, fail for any other registration state, with the reason that names it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Namespace,
        [AllowNull()][object]$Answer
    )

    $id = 'provider-' + (ConvertTo-ConnectEndpointSlug -Value $Namespace)
    $state = Get-ConnectMember -InputObject $Answer -Name 'registrationState'
    if ($state -isnot [string]) { return New-ConnectProbeCheck -Id $id -State 'unavailable' -Reason 'engine-error' }
    if ([string]::Equals($state, 'Registered', $script:Ordinal)) { return New-ConnectProbeCheck -Id $id -State 'pass' }
    $reason = 'not-registered'
    if ([string]::Equals($state, 'Registering', $script:Ordinal)) { $reason = 'registering' }
    elseif ([string]::Equals($state, 'Unregistering', $script:Ordinal)) { $reason = 'unregistering' }
    elseif (-not [string]::Equals($state, 'NotRegistered', $script:Ordinal) -and -not [string]::Equals($state, 'Unregistered', $script:Ordinal)) { return New-ConnectProbeCheck -Id $id -State 'unavailable' -Reason 'engine-error' }
    New-ConnectProbeCheck -Id $id -State 'fail' -Reason $reason
}

function Get-ConnectUnavailableAzureHalf {
    <#
    .SYNOPSIS
        The Azure half of a call that could not read Azure: state unavailable, with the reason and one check probe-azure that carries it. It contributes nothing else.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Reason)

    [pscustomobject][ordered]@{
        half         = 'azure'
        state        = 'unavailable'
        reason       = $Reason
        arc          = [ordered]@{ state = $null; agentVersion = $null; gatewayId = $null; resourceId = $null }
        connectivity = [ordered]@{ checks = @(New-ConnectProbeCheck -Id 'probe-azure' -State 'unavailable' -Reason $Reason) }
        backup       = [ordered]@{ mars = [ordered]@{ registered = $null; vaultId = $null; lastBackupAt = $null } }
        defender     = [ordered]@{ state = 'unknown' }
        limits       = @()
    }
}

function Invoke-ConnectAzureProbe {
    <#
    .SYNOPSIS
        The Azure half of discovery for ONE machine: its Arc resource, the registration of the providers, the Defender plan, the vault that protects it and the networks and platforms around it.

    .DESCRIPTION
        Reads through Invoke-ScanAzRest (GET) and Invoke-ScanAzGraph (a Resource Graph query, a POST that reads) and nothing else. With no -MachineResourceId the half is
        unavailable(customer-config) and nothing is read; an id that is not the id of an Arc-enabled server is ConnectConfigError before any call. Each read is its own step:
        a read that fails becomes a check unavailable(role) for a 401 or 403, unavailable(timeout) when the deadline of the context passed, unavailable(engine-error) otherwise, and the rest of
        the probe goes on. A provider that is not registered is the check provider-<namespace> fail(not-registered) and never an error; an empty Resource Graph answer is no evidence that a provider is
        registered. The machine that Azure does not know, or whose provider is missing, is arc.state absent.

        The subscription of every subscription-scoped read is the subscription of the machine, whatever subscription the context has.

    .PARAMETER Context
        The stage context, from New-StageContext. Its deadline is honoured by the wrapper.

    .PARAMETER MachineResourceId
        The Azure Resource Manager id of the Arc-enabled server. The module passes options.machineResourceId, the standalone script the arc.resourceId of the host half.

    .OUTPUTS
        A [pscustomobject] half with the members of the report and half, state and reason.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowNull()][AllowEmptyString()][string]$MachineResourceId
    )

    if ([string]::IsNullOrEmpty($MachineResourceId)) { return Get-ConnectUnavailableAzureHalf -Reason 'customer-config' }
    $machine = ConvertTo-ConnectMachineScope -MachineResourceId $MachineResourceId
    $subscription = $machine.SubscriptionId
    $checks = [System.Collections.Generic.List[object]]::new()
    $limits = [System.Collections.Generic.List[string]]::new()
    $arc = [ordered]@{ state = $null; agentVersion = $null; gatewayId = $null; resourceId = $null }
    $mars = [ordered]@{ registered = $null; vaultId = $null; lastBackupAt = $null }
    $defender = 'unknown'

    foreach ($namespace in $script:ProviderNamespace) {
        $uri = "/subscriptions/$subscription/providers/${namespace}?api-version=$(Get-ConnectApiVersion -Service 'resources')"
        try { $checks.Add((ConvertTo-ConnectProviderCheck -Namespace $namespace -Answer (Invoke-ScanAzRest -Context $Context -Uri $uri))) }
        catch {
            $checks.Add((New-ConnectProbeCheck -Id ('provider-' + (ConvertTo-ConnectEndpointSlug -Value $namespace)) -State 'unavailable' -Reason (Get-ConnectUnavailableReason -Kind (Get-ConnectAzureFailure -ErrorRecord $_))))
        }
    }

    $machineFound = $false
    try {
        $answer = Invoke-ScanAzRest -Context $Context -Uri "$($machine.ResourceId)?api-version=$(Get-ConnectApiVersion -Service 'hybridcompute')"
        $properties = Get-ConnectMember -InputObject $answer -Name 'properties'
        $status = Get-ConnectMember -InputObject $properties -Name $script:ArcMachineStatusMember
        if ($status -isnot [string] -or $status.Trim().Length -eq 0) { $checks.Add((New-ConnectProbeCheck -Id 'probe-arc' -State 'unavailable' -Reason 'engine-error')) }
        else {
            $machineFound = $true
            $arc.state = 'disconnected'
            if ([string]::Equals($status.Trim(), 'Connected', [System.StringComparison]::OrdinalIgnoreCase)) { $arc.state = 'connected' }
            $arc.agentVersion = ConvertTo-ConnectText -Value (Get-ConnectMember -InputObject $properties -Name $script:ArcMachineAgentVersionMember)
            $arc.gatewayId = ConvertTo-ConnectResourceIdText -Value (Get-ConnectFirstMember -InputObject $properties -Name $script:ArcMachineGatewayMember)
            $arc.resourceId = ConvertTo-ConnectResourceIdText -Value $machine.ResourceId
        }
    }
    catch {
        $kind = Get-ConnectAzureFailure -ErrorRecord $_
        if ([string]::Equals($kind, 'absent', $script:Ordinal)) { $arc.state = 'absent' }
        else { $checks.Add((New-ConnectProbeCheck -Id 'probe-arc' -State 'unavailable' -Reason (Get-ConnectUnavailableReason -Kind $kind))) }
    }

    $extensionSignal = $false
    if ($machineFound) {
        try {
            $answer = Invoke-ScanAzRest -Context $Context -Uri "$($machine.ResourceId)/extensions?api-version=$(Get-ConnectApiVersion -Service 'hybridcompute')"
            $values = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject $answer -Name 'value')
            foreach ($extension in $values) {
                $name = Get-ConnectMember -InputObject $extension -Name 'name'
                if ($name -is [string] -and @($script:DefenderExtensionName | Where-Object { [string]::Equals($_, $name, $script:Ordinal) }).Count -gt 0) { $extensionSignal = $true }
            }
        }
        catch { $checks.Add((New-ConnectProbeCheck -Id 'probe-arc-extensions' -State 'unavailable' -Reason (Get-ConnectUnavailableReason -Kind (Get-ConnectAzureFailure -ErrorRecord $_)))) }
    }

    try {
        $answer = Invoke-ScanAzRest -Context $Context -Uri "/subscriptions/$subscription/providers/Microsoft.Security/pricings?api-version=$(Get-ConnectApiVersion -Service 'defenderpricing')"
        $plans = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject $answer -Name 'value')
        foreach ($plan in $plans) {
            if (-not [string]::Equals([string](Get-ConnectMember -InputObject $plan -Name 'name'), $script:DefenderPlanName, $script:Ordinal)) { continue }
            $tier = Get-ConnectMember -InputObject (Get-ConnectMember -InputObject $plan -Name 'properties') -Name 'pricingTier'
            if ($tier -is [string]) { $defender = $(if ([string]::Equals($tier, 'Standard', $script:Ordinal)) { 'enabled' } else { 'not-enabled' }) }
        }
    }
    catch { $checks.Add((New-ConnectProbeCheck -Id 'probe-defender-plan' -State 'unavailable' -Reason (Get-ConnectUnavailableReason -Kind (Get-ConnectAzureFailure -ErrorRecord $_)))) }
    if ($defender -ceq 'unknown' -and $extensionSignal) { $defender = 'enabled' }

    try {
        $result = Invoke-ScanAzGraph -Context $Context -SubscriptionId $subscription -Query $script:VaultItemQuery
        $hit = $null
        foreach ($row in $result.Rows) {
            $friendly = [string](Get-ConnectMember -InputObject $row -Name 'friendlyName')
            $container = [string](Get-ConnectMember -InputObject $row -Name 'containerName')
            if ([string]::Equals($friendly, $machine.Name, [System.StringComparison]::OrdinalIgnoreCase) -or $container.StartsWith($machine.Name + ';', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($container, $machine.Name, [System.StringComparison]::OrdinalIgnoreCase)) { $hit = $row; break }
        }
        if ($null -ne $hit) {
            $checks.Add((New-ConnectProbeCheck -Id 'vault-protection' -State 'pass'))
            $mars.registered = $true
            $itemId = [string](Get-ConnectMember -InputObject $hit -Name 'id')
            $cut = $itemId.IndexOf('/backupFabrics/', [System.StringComparison]::OrdinalIgnoreCase)
            if ($cut -gt 0) { $mars.vaultId = ConvertTo-ConnectResourceIdText -Value $itemId.Substring(0, $cut) }
            $mars.lastBackupAt = ConvertTo-ConnectUtcText -Value (Get-ConnectMember -InputObject $hit -Name 'lastBackupTime')
        }
        elseif ($result.Truncated) { $checks.Add((New-ConnectProbeCheck -Id 'vault-protection' -State 'unavailable' -Reason 'timeout')) }
        else { $checks.Add((New-ConnectProbeCheck -Id 'vault-protection' -State 'fail' -Reason 'no-vault-item')) }
    }
    catch { $checks.Add((New-ConnectProbeCheck -Id 'vault-protection' -State 'unavailable' -Reason (Get-ConnectUnavailableReason -Kind (Get-ConnectAzureFailure -ErrorRecord $_)))) }

    try {
        $result = Invoke-ScanAzGraph -Context $Context -SubscriptionId $subscription -Query $script:ScvmmArcSqlQuery
        foreach ($row in $result.Rows) {
            $type = [string](Get-ConnectMember -InputObject $row -Name 'type')
            $count = Get-ConnectMember -InputObject $row -Name 'count_'
            if ($count -isnot [int] -and $count -isnot [long]) { continue }
            if ($count -le 0) { continue }
            if ([string]::Equals($type, 'microsoft.scvmm/vmmservers', [System.StringComparison]::OrdinalIgnoreCase) -and -not $limits.Contains('scvmm-onboarding-ended')) { $limits.Add('scvmm-onboarding-ended') }
            if ([string]::Equals($type, 'microsoft.azurearcdata/sqlserverinstances', [System.StringComparison]::OrdinalIgnoreCase) -and -not $limits.Contains('arc-sql-not-vaulted')) { $limits.Add('arc-sql-not-vaulted') }
        }
        if ($result.Truncated) { $checks.Add((New-ConnectProbeCheck -Id 'probe-scvmm-arcsql' -State 'unavailable' -Reason 'timeout')) }
    }
    catch { $checks.Add((New-ConnectProbeCheck -Id 'probe-scvmm-arcsql' -State 'unavailable' -Reason (Get-ConnectUnavailableReason -Kind (Get-ConnectAzureFailure -ErrorRecord $_)))) }

    try {
        $result = Invoke-ScanAzGraph -Context $Context -SubscriptionId $subscription -Query $script:AzureLocalQuery
        if (@($result.Rows).Count -gt 0) { $limits.Add('azure-local-mabs-route') }
        elseif ($result.Truncated) { $checks.Add((New-ConnectProbeCheck -Id 'probe-azure-local' -State 'unavailable' -Reason 'timeout')) }
    }
    catch { $checks.Add((New-ConnectProbeCheck -Id 'probe-azure-local' -State 'unavailable' -Reason (Get-ConnectUnavailableReason -Kind (Get-ConnectAzureFailure -ErrorRecord $_)))) }

    try {
        $result = Invoke-ScanAzGraph -Context $Context -SubscriptionId $subscription -Query $script:ExpressRouteQuery
        if (@($result.Rows).Count -eq 0) {
            if ($result.Truncated) { $checks.Add((New-ConnectProbeCheck -Id 'network-expressroute' -State 'unavailable' -Reason 'timeout')) }
            else { $checks.Add((New-ConnectProbeCheck -Id 'network-expressroute' -State 'not-applicable' -Reason 'none-found')) }
        }
        else {
            $healthy = @($result.Rows | Where-Object {
                    $properties = Get-ConnectMember -InputObject $_ -Name 'properties'
                    [string]::Equals([string](Get-ConnectMember -InputObject $properties -Name 'circuitProvisioningState'), 'Enabled', $script:Ordinal) -and [string]::Equals([string](Get-ConnectMember -InputObject $properties -Name 'serviceProviderProvisioningState'), 'Provisioned', $script:Ordinal)
                })
            if ($healthy.Count -gt 0) { $checks.Add((New-ConnectProbeCheck -Id 'network-expressroute' -State 'pass')) }
            elseif ($result.Truncated) { $checks.Add((New-ConnectProbeCheck -Id 'network-expressroute' -State 'unavailable' -Reason 'timeout')) }
            else { $checks.Add((New-ConnectProbeCheck -Id 'network-expressroute' -State 'fail' -Reason 'not-provisioned')) }
        }
    }
    catch { $checks.Add((New-ConnectProbeCheck -Id 'network-expressroute' -State 'unavailable' -Reason (Get-ConnectUnavailableReason -Kind (Get-ConnectAzureFailure -ErrorRecord $_)))) }

    try {
        $result = Invoke-ScanAzGraph -Context $Context -SubscriptionId $subscription -Query $script:VpnQuery
        if (@($result.Rows).Count -eq 0) {
            if ($result.Truncated) { $checks.Add((New-ConnectProbeCheck -Id 'network-vpn' -State 'unavailable' -Reason 'timeout')) }
            else { $checks.Add((New-ConnectProbeCheck -Id 'network-vpn' -State 'not-applicable' -Reason 'none-found')) }
        }
        else {
            $connected = @($result.Rows | Where-Object { [string]::Equals([string](Get-ConnectMember -InputObject (Get-ConnectMember -InputObject $_ -Name 'properties') -Name 'connectionStatus'), 'Connected', $script:Ordinal) })
            if ($connected.Count -gt 0) { $checks.Add((New-ConnectProbeCheck -Id 'network-vpn' -State 'pass')) }
            elseif ($result.Truncated) { $checks.Add((New-ConnectProbeCheck -Id 'network-vpn' -State 'unavailable' -Reason 'timeout')) }
            else { $checks.Add((New-ConnectProbeCheck -Id 'network-vpn' -State 'fail' -Reason 'not-connected')) }
        }
    }
    catch { $checks.Add((New-ConnectProbeCheck -Id 'network-vpn' -State 'unavailable' -Reason (Get-ConnectUnavailableReason -Kind (Get-ConnectAzureFailure -ErrorRecord $_)))) }

    $orderedLimit = @($script:LimitFinding.Keys | Where-Object { $limits.Contains($_) })
    [pscustomobject][ordered]@{
        half         = 'azure'
        state        = 'read'
        reason       = ''
        arc          = $arc
        connectivity = [ordered]@{ checks = $checks.ToArray() }
        backup       = [ordered]@{ mars = $mars }
        defender     = [ordered]@{ state = $defender }
        limits       = $orderedLimit
    }
}

# ---- the merge ----

function Get-ConnectHalfView {
    <#
    .SYNOPSIS
        One half, or a host report, as the same view: whether it contributed, its reason when it did not, and every member that a merge reads, with $null for what is absent.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Half)

    $view = [ordered]@{ Present = $false; Reason = ''; Host = $null; Arc = $null; Checks = @(); Mars = $null; Mabs = $null; Defender = 'unknown'; Sources = @(); Limits = @() }
    if ($null -eq $Half) { return [pscustomobject]$view }
    $state = Get-ConnectMember -InputObject $Half -Name 'state'
    if ($state -is [string] -and [string]::Equals($state, 'unavailable', $script:Ordinal)) { $view.Reason = [string](Get-ConnectMember -InputObject $Half -Name 'reason') }
    else { $view.Present = $true }
    $view.Host = Get-ConnectMember -InputObject $Half -Name 'host'
    $view.Arc = Get-ConnectMember -InputObject $Half -Name 'arc'
    $connectivity = Get-ConnectMember -InputObject $Half -Name 'connectivity'
    $view.Checks = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject $connectivity -Name 'checks')
    $backup = Get-ConnectMember -InputObject $Half -Name 'backup'
    $view.Mars = Get-ConnectMember -InputObject $backup -Name 'mars'
    $view.Mabs = Get-ConnectMember -InputObject $backup -Name 'mabs'
    $defender = Get-ConnectMember -InputObject (Get-ConnectMember -InputObject $Half -Name 'defender') -Name 'state'
    if ($defender -is [string]) { $view.Defender = $defender }
    $view.Sources = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject $Half -Name 'sources')
    $view.Limits = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject $Half -Name 'limits')
    [pscustomobject]$view
}

function Merge-ConnectArcState {
    <#
    .SYNOPSIS
        The state of the Arc agent from what the host and Azure each say: the one that is known when only one is; the common value when they agree; disconnected when they differ.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$HostState,
        [AllowNull()][object]$AzureState
    )

    $hostKnown = $HostState -is [string] -and $HostState.Length -gt 0
    $azureKnown = $AzureState -is [string] -and $AzureState.Length -gt 0
    if (-not $hostKnown -and -not $azureKnown) { return $null }
    if (-not $hostKnown) { return $AzureState }
    if (-not $azureKnown) { return $HostState }
    if ([string]::Equals($HostState, $AzureState, $script:Ordinal)) { return $HostState }
    'disconnected'
}

function Merge-ConnectDefenderState {
    <#
    .SYNOPSIS
        The Defender state from the two halves: unknown when neither knows; enabled when every half that knows says enabled; not-enabled otherwise.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][string]$HostState,
        [AllowNull()][string]$AzureState
    )

    $known = @(@($HostState, $AzureState) | Where-Object { $_ -is [string] -and ([string]::Equals($_, 'enabled', $script:Ordinal) -or [string]::Equals($_, 'not-enabled', $script:Ordinal)) })
    if ($known.Count -eq 0) { return 'unknown' }
    if (@($known | Where-Object { [string]::Equals($_, 'not-enabled', $script:Ordinal) }).Count -gt 0) { return 'not-enabled' }
    'enabled'
}

function Get-ConnectFirstNonNull {
    <#
    .SYNOPSIS
        The first of the values that is not $null, or $null.
    #>
    [CmdletBinding()]
    param([AllowNull()][object[]]$Value)

    foreach ($candidate in $Value) { if ($null -ne $candidate) { return , $candidate } }
    $null
}

function Merge-ConnectDiscoveryReport {
    <#
    .SYNOPSIS
        The ConnectDiscoveryReport 2.0 of the halves that were read, with the coverage worked out from their checks.

    .DESCRIPTION
        -HostHalf is the answer of Invoke-ConnectHostProbe or a host report that Read-ConnectHostReport returned; -AzureHalf is the answer of Invoke-ConnectAzureProbe. A half that is
        $null, or whose state is unavailable, did not contribute (an unavailable Azure half still leaves its check). At least one half must have contributed, else ConnectConfigError.

        Coverage: scope is host, azure or both, by the halves that contributed. One half alone is partial, with the reason of the Azure half when it was unavailable and customer-config
        otherwise. Both are complete unless a check is unavailable: then partial, with the reason of the first unavailable check, host checks first.

        The members: host from the host half; arc state merged (Merge-ConnectArcState), agentVersion and resourceId from the Azure half first, then the host's, gatewayId from the Azure half first;
        the checks of the host half and then of the Azure half; MARS from the host half with registered, vaultId and lastBackupAt filled by the Azure half where the host has none; MABS and the
        sources from the host half; Defender merged (Merge-ConnectDefenderState); the limits from the halves, in a fixed order, each once. The members that no half read are null.

    .PARAMETER GeneratedAt
        The instant of the report; the default is now. It is written in UTC to the second.

    .OUTPUTS
        An [ordered] dictionary with the members of the report.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [AllowNull()][object]$HostHalf,
        [AllowNull()][object]$AzureHalf,
        [datetime]$GeneratedAt = [datetime]::UtcNow
    )

    $hostView = Get-ConnectHalfView -Half $HostHalf
    $azureView = Get-ConnectHalfView -Half $AzureHalf
    if (-not $hostView.Present -and -not $azureView.Present) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'Neither half of discovery was read, so there is nothing to report.') }

    $scope = 'both'
    if ($hostView.Present -and -not $azureView.Present) { $scope = 'host' } elseif ($azureView.Present -and -not $hostView.Present) { $scope = 'azure' }

    $checks = [System.Collections.Generic.List[object]]::new()
    foreach ($view in @($hostView, $azureView)) {
        foreach ($check in $view.Checks) {
            $state = [string](Get-ConnectMember -InputObject $check -Name 'state')
            $reason = ConvertTo-ConnectBoundedText -Text ([string](Get-ConnectMember -InputObject $check -Name 'reason')) -MaxChars $script:TextMax
            if ([string]::Equals($state, 'unavailable', $script:Ordinal) -and -not $script:TokenRegex.IsMatch($reason)) { $reason = 'engine-error' }
            $checks.Add([ordered]@{ id = [string](Get-ConnectMember -InputObject $check -Name 'id'); state = $state; reason = $reason })
        }
    }
    if ($checks.Count -gt $script:CheckMax) { $checks.RemoveRange($script:CheckMax, $checks.Count - $script:CheckMax) }

    $coverageState = 'complete'
    $coverageReason = $null
    if ($scope -ceq 'both') {
        $firstUnavailable = @($checks | Where-Object { [string]::Equals($_.state, 'unavailable', $script:Ordinal) } | Select-Object -First 1)
        if ($firstUnavailable.Count -gt 0) {
            $coverageState = 'partial'
            $coverageReason = [string]$firstUnavailable[0].reason
        }
    }
    else {
        $coverageState = 'partial'
        $coverageReason = 'customer-config'
        if (-not $azureView.Present -and $azureView.Reason.Length -gt 0) { $coverageReason = $azureView.Reason }
    }

    $hostMember = [ordered]@{ os = $null; osVersion = $null; architecture = $null; role = $null; hypervisor = $null; isServerCore = $null }
    if ($hostView.Present -and $null -ne $hostView.Host) {
        foreach ($name in @($hostMember.Keys)) { $hostMember[$name] = Get-ConnectMember -InputObject $hostView.Host -Name $name }
    }

    $arcMember = [ordered]@{
        state        = Merge-ConnectArcState -HostState (Get-ConnectMember -InputObject $hostView.Arc -Name 'state') -AzureState (Get-ConnectMember -InputObject $azureView.Arc -Name 'state')
        agentVersion = Get-ConnectFirstNonNull -Value @((Get-ConnectMember -InputObject $azureView.Arc -Name 'agentVersion'), (Get-ConnectMember -InputObject $hostView.Arc -Name 'agentVersion'))
        gatewayId    = Get-ConnectFirstNonNull -Value @((Get-ConnectMember -InputObject $azureView.Arc -Name 'gatewayId'), (Get-ConnectMember -InputObject $hostView.Arc -Name 'gatewayId'))
        resourceId   = Get-ConnectFirstNonNull -Value @((Get-ConnectMember -InputObject $azureView.Arc -Name 'resourceId'), (Get-ConnectMember -InputObject $hostView.Arc -Name 'resourceId'))
    }

    $marsMember = [ordered]@{
        installed    = Get-ConnectMember -InputObject $hostView.Mars -Name 'installed'
        version      = Get-ConnectMember -InputObject $hostView.Mars -Name 'version'
        registered   = Get-ConnectFirstNonNull -Value @((Get-ConnectMember -InputObject $hostView.Mars -Name 'registered'), (Get-ConnectMember -InputObject $azureView.Mars -Name 'registered'))
        vaultId      = Get-ConnectFirstNonNull -Value @((Get-ConnectMember -InputObject $hostView.Mars -Name 'vaultId'), (Get-ConnectMember -InputObject $azureView.Mars -Name 'vaultId'))
        lastBackupAt = Get-ConnectFirstNonNull -Value @((Get-ConnectUtcOrNull -Value (Get-ConnectMember -InputObject $hostView.Mars -Name 'lastBackupAt')), (Get-ConnectUtcOrNull -Value (Get-ConnectMember -InputObject $azureView.Mars -Name 'lastBackupAt')))
    }
    $mabsMember = [ordered]@{
        installed = Get-ConnectMember -InputObject $hostView.Mabs -Name 'installed'
        version   = Get-ConnectMember -InputObject $hostView.Mabs -Name 'version'
    }

    $sourceMember = [System.Collections.Generic.List[object]]::new()
    if ($hostView.Present) {
        foreach ($item in $hostView.Sources) {
            $entry = [ordered]@{ kind = Get-ConnectMember -InputObject $item -Name 'kind'; name = Get-ConnectMember -InputObject $item -Name 'name' }
            foreach ($optional in @('protocol', 'fileSystem')) {
                $value = Get-ConnectMember -InputObject $item -Name $optional
                if ($null -ne $value) { $entry[$optional] = $value }
            }
            $sourceMember.Add($entry)
        }
    }
    $limitSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($view in @($hostView, $azureView)) {
        foreach ($item in $view.Limits) {
            $id = $item
            if ($item -isnot [string]) { $id = Get-ConnectMember -InputObject $item -Name 'id' }
            if ($id -is [string]) { [void]$limitSet.Add($id) }
        }
    }
    $limitMember = @($script:LimitFinding.Keys | Where-Object { $limitSet.Contains($_) } | ForEach-Object { [ordered]@{ id = $_ } })

    [ordered]@{
        schemaVersion = $script:ReportSchemaVersion
        generatedAt   = $GeneratedAt.ToUniversalTime().ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture)
        host          = $hostMember
        arc           = $arcMember
        connectivity  = [ordered]@{ checks = $checks.ToArray() }
        backup        = [ordered]@{ mars = $marsMember; mabs = $mabsMember }
        defender      = [ordered]@{ state = Merge-ConnectDefenderState -HostState $hostView.Defender -AzureState $azureView.Defender }
        sources       = $sourceMember.ToArray()
        limits        = $limitMember
        coverage      = [ordered]@{ state = $coverageState; reason = $coverageReason; scope = $scope }
    }
}

function Get-ConnectUtcOrNull {
    <#
    .SYNOPSIS
        An instant as the text of the schema, or $null: the one normalisation of a time that a half or a report carries (a host report that was read has [datetime] values).
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    ConvertTo-ConnectUtcText -Value $Value
}

# ---- the report as a file, the schema, the findings ----

function Get-ConnectReportSchemaText {
    <#
    .SYNOPSIS
        The text of the report schema, proven to refuse the empty object: Test-Json says True for every document when it cannot read its schema and the error is silenced.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not (Test-Path -LiteralPath $script:SchemaFile -PathType Leaf)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The report schema is missing.') }
    $text = [System.IO.File]::ReadAllText($script:SchemaFile)
    if (Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The report schema accepts an empty object, so it cannot be trusted.') }
    $text
}

function Test-ConnectDiscoveryReport {
    <#
    .SYNOPSIS
        Whether a report is valid under connect-discovery-report.schema.json: { valid, errors[] }. The errors name places and never repeat a value.

    .PARAMETER Report
        The report as JSON text or as an object; $null and anything that cannot be written as JSON are not valid.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][object]$Report)

    $schema = Get-ConnectReportSchemaText
    $text = $null
    if ($Report -is [string]) { $text = $Report }
    elseif ($null -ne $Report) {
        try { $text = ConvertTo-Json -InputObject $Report -Depth 10 -Compress }
        catch { $text = $null }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return [pscustomobject][ordered]@{ valid = $false; errors = [string[]]@('The report is empty or cannot be written as JSON.') } }
    $problem = $null
    $valid = [bool](Test-Json -Json $text -Schema $schema -ErrorAction SilentlyContinue -ErrorVariable problem)
    $messages = [string[]]@($problem | ForEach-Object { ConvertTo-ConnectBoundedText -Text ([string]$_.Exception.Message) -MaxChars 300 })
    [pscustomobject][ordered]@{ valid = $valid; errors = $messages }
}

function Read-ConnectHostReport {
    <#
    .SYNOPSIS
        A host half from a file that Get-ForgeHostDiscovery.ps1 wrote: bounded, valid under the schema, of scope host and clean for Test-ConnectSecretFree. Anything else is a typed error.

    .DESCRIPTION
        ConnectConfigError for a path that is empty or holds a character that a path cannot hold, a file that does not exist, a file that is not .json, a file above 256 KiB, JSON that the
        schema refuses and a report that is not of scope host; ConnectSecretError when the report holds a secret (the values that the file decodes to are scanned, so a secret that is written with
        JSON escapes is found too). The messages are fixed and name no path. The function touches no host.

    .PARAMETER Path
        The file, absolute or relative to the current location.

    .OUTPUTS
        The report as an object (ConvertFrom-Json); its times are [datetime] values, which Merge-ConnectDiscoveryReport writes back as text.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.IndexOfAny([System.IO.Path]::GetInvalidPathChars()) -ge 0) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The host report path is empty or holds a character that a path cannot hold.')
    }
    $full = $null
    try { $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) }
    catch { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The host report path cannot be resolved.') }
    if (-not [string]::Equals([System.IO.Path]::GetExtension($full), '.json', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The host report is a .json file.')
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The host report does not exist.') }
    if ((Get-Item -LiteralPath $full).Length -gt $script:HostReportMaxBytes) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The host report is larger than 256 KiB.') }
    $text = [System.IO.File]::ReadAllText($full)
    $verdict = Test-ConnectDiscoveryReport -Report $text
    if (-not $verdict.valid) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The host report is not valid under the report schema.') }
    $report = $text | ConvertFrom-Json -Depth 20
    if (-not [string]::Equals([string]$report.coverage.scope, 'host', $script:Ordinal)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The host report must be of scope host.') }
    if (-not (Test-ConnectSecretFree -InputObject $report).clean) { throw (Get-ConnectErrorRecord -Id 'ConnectSecretError' -Message 'The host report holds a secret.') }
    $report
}

function Get-ConnectDiscoveryFinding {
    <#
    .SYNOPSIS
        The stage-result findings of a report: one for each check that failed (medium for an endpoint, low for any other), one for each check that is unavailable (low) and one for each limit (info).

    .PARAMETER Report
        A report, as the merge returns it or as a file read back.

    .OUTPUTS
        Finding dictionaries { id, severity, category, title, resourceRef?, remediation? } for New-StageModuleResult, in the order of the report.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][AllowNull()][object]$Report)

    $arc = Get-ConnectMember -InputObject $Report -Name 'arc'
    $machine = ConvertTo-ConnectResourceIdText -Value (Get-ConnectMember -InputObject $arc -Name 'resourceId')
    $checks = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject (Get-ConnectMember -InputObject $Report -Name 'connectivity') -Name 'checks')
    foreach ($check in $checks) {
        $id = [string](Get-ConnectMember -InputObject $check -Name 'id')
        $state = [string](Get-ConnectMember -InputObject $check -Name 'state')
        $reason = ConvertTo-ConnectBoundedText -Text ([string](Get-ConnectMember -InputObject $check -Name 'reason')) -MaxChars 80
        if ($id.Length -eq 0) { continue }
        $finding = $null
        if ([string]::Equals($state, 'fail', $script:Ordinal)) {
            $severity = 'low'
            if ($id.StartsWith('endpoint-', $script:Ordinal)) { $severity = 'medium' }
            $finding = [ordered]@{ id = "check-$id"; severity = $severity; category = 'configuration'; title = "Discovery check $id failed ($reason)." }
            if ($id.StartsWith('provider-', $script:Ordinal)) { $finding['remediation'] = 'An operator registers the resource provider in the subscription; discovery changes nothing.' }
        }
        elseif ([string]::Equals($state, 'unavailable', $script:Ordinal)) {
            $finding = [ordered]@{ id = "check-$id"; severity = 'low'; category = 'configuration'; title = "Discovery could not answer check $id ($reason)." }
        }
        if ($null -eq $finding) { continue }
        if ($null -ne $machine) { $finding['resourceRef'] = $machine }
        $finding
    }
    $limits = ConvertTo-ConnectList -Value (Get-ConnectMember -InputObject $Report -Name 'limits')
    foreach ($limit in $limits) {
        $limitId = [string](Get-ConnectMember -InputObject $limit -Name 'id')
        if (-not $script:LimitFinding.Contains($limitId)) { continue }
        [ordered]@{ id = "limit-$limitId"; severity = 'info'; category = 'configuration'; title = [string]$script:LimitFinding[$limitId] }
    }
}

# ---- the standalone entry ----

function New-ConnectStandaloneContext {
    <#
    .SYNOPSIS
        The stage context of a standalone caller, from New-StageContext and never by hand: the placeholder run, region, groups and CELL type of the recipe, the
        subscription of the machine and an artifacts folder under the system temp path that nothing creates, so nothing has to be removed.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$SubscriptionId)

    $stamp = [datetime]::UtcNow.ToString('yyyyMMddHHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
    $artifacts = Join-Path ([System.IO.Path]::GetTempPath()) ('connect-discovery-' + $stamp + '-' + [System.Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-StageContext -Stage 'protect' -RunId "connect-$stamp" -SubscriptionId $SubscriptionId -Region 'global' -SourceCellRg 'connect-scope' -TwinRg 'connect-no-twin' -CellType 'validation-twin' -ArtifactsDir $artifacts
}

function Invoke-ConnectDiscovery {
    <#
    .SYNOPSIS
        Discovery of this machine, start to end, for a caller that has no stage context: the host half, the Azure half unless it is skipped, and the merged report.

    .DESCRIPTION
        The host half is read first. Unless -SkipAzureSide is given, the Azure half is read for the machine of -MachineResourceId or, with none, the arc.resourceId that the host half found;
        with neither, the Azure half is unavailable(customer-config) and no context is built and nothing is read from Azure. The context is built with New-StageContext only when the first
        Azure call is about to be made, never under -SkipAzureSide, and an explicit machine id that is not an Arc-enabled server's is ConnectConfigError before anything is read.

    .PARAMETER SkipAzureSide
        Read the host half only: the report is partial with customer-config because the Azure half did not contribute.

    .PARAMETER MachineResourceId
        The Azure Resource Manager id of the Arc-enabled server; it wins over the id that the host half found.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [switch]$SkipAzureSide,
        [AllowNull()][AllowEmptyString()][string]$MachineResourceId
    )

    if (-not [string]::IsNullOrEmpty($MachineResourceId)) { [void](ConvertTo-ConnectMachineScope -MachineResourceId $MachineResourceId) }
    $hostHalf = Invoke-ConnectHostProbe
    $azureHalf = $null
    if (-not $SkipAzureSide) {
        $machine = $MachineResourceId
        if ([string]::IsNullOrEmpty($machine)) {
            $found = [string](Get-ConnectMember -InputObject $hostHalf.arc -Name 'resourceId')
            if (Test-ConnectMachineResourceId -Value $found) { $machine = $found }
        }
        if ([string]::IsNullOrEmpty($machine)) { $azureHalf = Get-ConnectUnavailableAzureHalf -Reason 'customer-config' }
        else {
            $scope = ConvertTo-ConnectMachineScope -MachineResourceId $machine
            $context = New-ConnectStandaloneContext -SubscriptionId $scope.SubscriptionId
            $azureHalf = Invoke-ConnectAzureProbe -Context $context -MachineResourceId $machine
        }
    }
    $report = Merge-ConnectDiscoveryReport -HostHalf $hostHalf -AzureHalf $azureHalf
    if (-not (Test-ConnectDiscoveryReport -Report $report).valid) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The discovery report that was built is not valid under the report schema.') }
    $report
}

Export-ModuleMember -Function Invoke-ConnectHostProbe, Invoke-ConnectAzureProbe, Merge-ConnectDiscoveryReport, Invoke-ConnectDiscovery, Read-ConnectHostReport, Test-ConnectDiscoveryReport, Get-ConnectDiscoveryFinding, Test-ConnectMachineResourceId
