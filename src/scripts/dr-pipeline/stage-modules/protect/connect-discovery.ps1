#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module connect-discovery: read-only discovery of one machine for Forge Connect, as one native stage-module result.

.DESCRIPTION
    A stage module script takes the stage-module entrypoint: -Context, -Options and -Preflight. This one is an operator tool of the stage protect.

    Options (both optional, both text):
        machineResourceId   the Azure Resource Manager id of the Arc-enabled server; the Azure half of discovery is read for it (GET and Resource Graph only)
        hostReportPath      a host report that Get-ForgeHostDiscovery.ps1 wrote; it is read through Read-ConnectHostReport (a .json file of at most 256 KiB, valid under
                            the report schema, of scope host and free of secrets). The module never touches a host: a host half reaches it only as this file.

    With neither option the result is unavailable(customer-config). With an option that is not usable (an id that is not an Arc-enabled server's, a host report that cannot be
    read) the result is unavailable(customer-config) as well. Otherwise the halves that were given are merged into one ConnectDiscoveryReport 2.0: the coverage is complete only
    when both halves were read and no check is unavailable, and partial for the reason of the first unavailable check (customer-config when a half was not given) in every other case.
    The report is written to <ArtifactsDir>/connect/discovery-report.json and named in the evidence of the result. There is a finding for each failed or unavailable check and
    for each limit (category configuration), each id once.

    -Preflight returns one row, customer-config, and reads nothing from Azure and writes nothing.

.PARAMETER Context
    The stage context, from New-StageContext.

.PARAMETER Options
    A hashtable with the options above; an unknown key is ignored.

.PARAMETER Preflight
    Answer the checks that can be made without Azure and run nothing.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lib = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' 'lib'))
Import-Module (Join-Path $lib 'StageModule.Common.psm1')
Import-Module (Join-Path $lib 'ConnectDiscovery.psm1')

function Read-OptionText {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][hashtable]$Table,
        [Parameter(Mandatory)][string]$Name
    )

    if (-not $Table.ContainsKey($Name) -or $null -eq $Table[$Name]) { return [pscustomobject][ordered]@{ Given = $false; Valid = $true; Text = '' } }
    $value = $Table[$Name]
    if ($value -isnot [string]) { return [pscustomobject][ordered]@{ Given = $true; Valid = $false; Text = '' } }
    [pscustomobject][ordered]@{ Given = ($value.Length -gt 0); Valid = $true; Text = $value }
}

# How one half of the report went: skipped when it was not given, timedOut or failed when a check of it is unavailable, inspected otherwise.
function Get-HalfOutcome {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Half)

    if ($null -eq $Half) { return 'skipped' }
    $unavailable = @($Half.connectivity.checks | Where-Object { [string]::Equals([string]$_.state, 'unavailable', [System.StringComparison]::Ordinal) })
    if ($unavailable.Count -eq 0) { return 'inspected' }
    if (@($unavailable | Where-Object { [string]::Equals([string]$_.reason, 'timeout', [System.StringComparison]::Ordinal) }).Count -gt 0) { return 'timedOut' }
    'failed'
}

$machine = Read-OptionText -Table $Options -Name 'machineResourceId'
$hostOption = Read-OptionText -Table $Options -Name 'hostReportPath'

if ($Preflight) {
    $machineUsable = $machine.Given -and $machine.Valid -and (Test-ConnectMachineResourceId -Value $machine.Text)
    $hostUsable = $false
    if ($hostOption.Given -and $hostOption.Valid) {
        try { [void](Read-ConnectHostReport -Path $hostOption.Text); $hostUsable = $true }
        catch { $hostUsable = $false }
    }
    $anyGiven = $machine.Given -or $hostOption.Given
    $ok = $anyGiven -and (-not $machine.Given -or $machineUsable) -and (-not $hostOption.Given -or $hostUsable) -and $machine.Valid -and $hostOption.Valid
    $row = [ordered]@{ id = 'customer-config'; ok = [bool]$ok; kind = 'customer-config'; message = '' }
    if ($ok) { $row.message = 'The options that are given are usable.' }
    elseif (-not $anyGiven) { $row.message = 'Neither options.machineResourceId nor options.hostReportPath is given.' }
    else { $row.message = 'An option that is given is not usable: the machine resource id is not that of an Arc-enabled server, or the host report cannot be read.' }
    if (-not $ok) { $row.remediation = 'Set options.machineResourceId to the resource id of the Arc-enabled server and options.hostReportPath to the report that Get-ForgeHostDiscovery.ps1 wrote.' }
    return @([pscustomobject]$row)
}

$started = [datetime]::UtcNow
$stage = 'protect'
if ($null -ne $Context.PSObject.Properties['Stage']) { $stage = [string]$Context.Stage }
$common = @{ Stage = $stage; ModuleId = 'connect-discovery'; ModuleVersion = '1.0.0'; ModuleClass = 'operator-tool'; Maturity = 'ga' }

function New-UnavailableResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Reason)

    New-StageModuleResult @common -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState unavailable -Reason $Reason
}

if (-not $machine.Valid -or -not $hostOption.Valid -or (-not $machine.Given -and -not $hostOption.Given)) { return New-UnavailableResult -Reason 'customer-config' }

$hostHalf = $null
if ($hostOption.Given) {
    try { $hostHalf = Read-ConnectHostReport -Path $hostOption.Text }
    catch {
        if ($_.FullyQualifiedErrorId -cin @('ConnectConfigError', 'ConnectSecretError')) { return New-UnavailableResult -Reason 'customer-config' }
        throw
    }
}

$azureHalf = $null
if ($machine.Given) {
    if (-not (Test-ConnectMachineResourceId -Value $machine.Text)) { return New-UnavailableResult -Reason 'customer-config' }
    $azureHalf = Invoke-ConnectAzureProbe -Context $Context -MachineResourceId $machine.Text
}

$report = Merge-ConnectDiscoveryReport -HostHalf $hostHalf -AzureHalf $azureHalf
if (-not (Test-ConnectDiscoveryReport -Report $report).valid) { return New-UnavailableResult -Reason 'engine-error' }

$count = @{ inspected = 0; skipped = 0; timedOut = 0; failed = 0 }
foreach ($half in @($hostHalf, $azureHalf)) { $count[(Get-HalfOutcome -Half $half)]++ }
$scope = @{ unit = 'source'; total = 2; inspected = $count.inspected; skipped = $count.skipped; timedOut = $count.timedOut; failed = $count.failed }

$coverage = @{ CoverageState = 'partial'; Reason = [string]$report.coverage.reason; Scope = $scope }
if ([string]::Equals([string]$report.coverage.state, 'complete', [System.StringComparison]::Ordinal)) { $coverage = @{ CoverageState = 'complete'; Scope = $scope } }

$findings = [System.Collections.Generic.List[object]]::new()
$seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($finding in @(Get-ConnectDiscoveryFinding -Report $report)) {
    if ($seen.Add([string]$finding.id)) { $findings.Add($finding) }
}

$sources = [System.Collections.Generic.List[string]]::new()
if ($null -ne $hostHalf) { $sources.Add('host-report') }
if ($null -ne $azureHalf) { $sources.Add('azure-resource-manager'); $sources.Add('azure-resource-graph') }

$artifact = $null
try {
    $folder = Join-Path ([string]$Context.ArtifactsDir) 'connect'
    [void][System.IO.Directory]::CreateDirectory($folder)
    $path = Join-Path $folder 'discovery-report.json'
    [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $report -Depth 10))
    $artifact = $path
}
catch { $artifact = $null }

New-StageModuleResult @common @coverage -StartedAt $started -CompletedAt ([datetime]::UtcNow) -Source $sources.ToArray() -Finding $findings.ToArray() -ArtifactPath $artifact
