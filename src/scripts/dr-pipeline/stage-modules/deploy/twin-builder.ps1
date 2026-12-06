#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module twin-builder (stage deploy, class twin-builder): it turns the topology of the source group into the plan of the twin and the parameters of its template.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. The module reads the SourceTopology that topology-reader wrote (<ArtifactsDir>/stage-modules/deploy/topology-reader.topology.json, judged by
    Test-SourceTopology), asks TwinBuilder.psm1 for the plan and writes <ArtifactsDir>/stage-modules/deploy/twin-builder.plan.json and twin-builder.parameters.json (UTF-8 without a byte order mark, one line feed at the
    end). It deploys nothing, starts no process and reads one thing in Azure: the state of the twin group (Get-TwinGroupState of TwinStack.psm1, two GET calls through Invoke-ScanAzRest), in the body and never in -Preflight.

    The body, in order. The plan and parameters files of an earlier run are removed, so that a refusal leaves none behind. The clock is read once and handed to New-TwinPlan as -Now. The options, the topology and the
    name of the group are checked, and the plan is built for the state that the name allows (nothing is read yet). The SSH public key of a Linux shell is read from the environment variable FORGE_CELL_SSH_PUBKEY and checked.
    The group is read, Test-TwinGroupAdoptable decides, and the plan is built again for the state that was read (absent: create; owned-by-run: adopt; anything else: twin-group-conflict). The flavor is avm exactly when the
    profile of the stage deploy lists an enabled avm-blocks row. The plan is judged by Test-TwinPlan and the parameters are built; then both files are written.

    The result is the stage-result contract (New-StageModuleResult): complete, or partial with the Reason max-items (a kind of the topology was cut) or topology-unsupported (more than one network, or a security rule that names an application
    security group); scope unit kind, total 8, inspected the kinds that were not cut; evidence.artifactPath is the plan. A refusal is unavailable with the Reason customer-config, region, key-access, topology-unsupported,
    twin-group-conflict or engine-error, and no file. The stage-result contract has no Detail member: why a module is unavailable shows in the message of the -Preflight row. The SSH public key is in the parameters file as adminSshPublicKey
    and nowhere else: never in a result, a row, a message or a log.

    -Preflight answers rows {id, ok, kind, message, remediation} in the order customer-config, region, key-access and ends the list at the first row that is not ok; the id of that row is the reason of unavailable(<id>).
    A failure that the three ids do not name (the group name, a topology that cannot be built) is a failing row of its own, with the id of its reason. It reads the clock once and nothing in Azure, writes nothing and never
    throws: an unexpected failure is one row engine-error.

.PARAMETER Context
    The stage context of New-StageContext (RunId, Region, SubscriptionId, SourceCellRg, TwinRg, ArtifactsDir, Manifest, CellType and Extension.TtlMinutes are read).

.PARAMETER Options
    The options of the module, as the descriptor twin-builder.json defines them (the orchestrator merges the defaults of the descriptor first).

.PARAMETER Preflight
    Checks the prerequisites and returns rows; reads no resource and writes nothing.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$libRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', 'lib'))
# Plain imports, no -Force: another file keeps the modules that it holds, and a mock in the scope of a module is kept.
Import-Module (Join-Path $libRoot 'ScanJson.psm1')
Import-Module (Join-Path $libRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $libRoot 'StageModule.Common.psm1')
Import-Module (Join-Path $libRoot 'TopologyReader.psm1')
Import-Module (Join-Path $libRoot 'TwinStack.psm1')
Import-Module (Join-Path $libRoot 'TwinBuilder.psm1')

$moduleId = 'twin-builder'
$planName = 'twin-builder.plan.json'
$parametersName = 'twin-builder.parameters.json'
$topologyName = 'topology-reader.topology.json'
$sshKeyVariable = 'FORGE_CELL_SSH_PUBKEY'
$utf8 = [System.Text.UTF8Encoding]::new($false)

# What a failed check says, by its Detail (a token that names no value): the message of the pre-flight row and what to do about it.
$text = @{
    'run-id'                   = @('The run id is not 1 to 40 lower-case letters, digits and hyphens that start with a letter or a digit.', 'Give the run a valid run id.')
    'region'                   = @('The region of the run is not a valid Azure region name.', 'Use a region name of 3 to 30 lower-case letters and digits, such as westeurope.')
    'ttl'                      = @('The lifetime of the run is not a whole number of minutes from 1 to 20160.', 'Set the extension TtlMinutes of the run context within that range.')
    'options'                  = @('The options are not an object.', 'Give the options of the module as an object.')
    'unknown-option'           = @('The options name an option that this module does not have.', 'Use only the options of the descriptor twin-builder.json, spelled as written.')
    'shell-size-option'        = @('shellSize is not one of the approved sizes.', 'Set shellSize to Standard_D4s_v5, Standard_D8s_v5 or Standard_D16s_v5.')
    'shells-per-family-option' = @('shellsPerOsFamily is not a whole number from 1 to 3.', 'Set shellsPerOsFamily to 1, 2 or 3.')
    'os-families-option'       = @('osFamilies is not a list of linux and windows, each at most once.', 'Give osFamilies as a list of linux, windows or both, or leave it empty.')
    'security-type-option'     = @('securityType is not trustedLaunch or standard.', 'Set securityType to trustedLaunch or standard.')
    'images-option'            = @('images does not hold one valid image for linux and one for windows.', 'Give each image a publisher, an offer, a sku, a version (latest or three numbers) and a hyperVGeneration (V1 or V2).')
    'lab-option'               = @('lab is not a lower-case letter followed by 1 to 40 lower-case letters, digits and hyphens.', 'Set lab to a short lower-case name, or remove it.')
    'add-ons-option'           = @('addOns names an add-on, and this version builds none.', 'Leave addOns empty.')
    'tags-option'              = @('The option tags does not hold exactly the twelve ForgeTags as non-empty texts of at most 256 characters.', 'Set the twelve keys of the type ForgeTags of cell-core/types.bicep in the option tags.')
    'credential-vault-option'  = @('adminCredentialVaultId is not the resource id of a Key Vault.', 'Set adminCredentialVaultId to /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.KeyVault/vaults/<name>, or leave it empty.')
    'credential-name-option'   = @('adminCredentialName is not a secret name of 1 to 127 letters, digits and hyphens.', 'Set adminCredentialName to the name of the secret, or leave it empty.')
    'credential-reference'     = @('A Windows shell is planned and the pair adminCredentialVaultId and adminCredentialName is not set.', 'Set both options for the Key Vault secret that holds the administrator credential, or build no Windows shell.')
    'topology-missing'         = @('The source topology artifact was not found.', 'Run the module topology-reader first: it writes stage-modules/deploy/topology-reader.topology.json under the artifacts folder.')
    'topology-invalid'         = @('The source topology artifact does not match its schema.', 'Run the module topology-reader again and do not edit its artifact.')
    'ssh-key'                  = @('A Linux shell is planned and FORGE_CELL_SSH_PUBKEY does not hold one SSH public key line of an accepted type.', 'Set FORGE_CELL_SSH_PUBKEY to one public key line that starts with ssh-rsa, ssh-ed25519 or ecdsa-sha2-nistp256, 384 or 521.')
    'subscription'             = @('The subscription of the run is not a GUID.', 'Run the module in a context that has the subscription id of the run.')
    'unknown-next-hop'         = @('A route of the source has a next-hop type that is not in the documented vocabulary, and nothing is converted by guess.', 'Review the route tables of the source group.')
    'rule-ports'               = @('A security rule of the source has a port range that the twin cannot copy.', 'Review the security groups of the source group.')
    'no-shell-subnet'          = @('The source network has no subnet that a compute shell may use.', 'Give the source network a subnet that has no delegation.')
    'source-group'             = @('The twin group is the source group, and the twin is never built there.', 'Set the twin resource group of the run to another group.')
    'group-name'               = @('The twin group name is not a name that the twin may use: create needs exactly rg-forge-dt-16c- followed by the run id, adopt needs an allowed prefix.', 'Set the twin resource group of the run to the derived name.')
    'prefix'                   = @('The twin group does not start with an allowed prefix.', 'Set the twin resource group of the run to a group that starts with rg-forge-dt- or rg-forge-vtwin-.')
    'no-run-tag'               = @('The twin group exists and does not carry the drillId tag of this run.', 'Use a group that this run created, or remove the group.')
    'other-run'                = @('The twin group belongs to another run.', 'Use the group of this run, or give the run its own group.')
    'group-unreadable'         = @('The state of the twin group could not be read.', 'Check that the identity of the run can read the twin resource group, and run again.')
    'plan-invalid'             = @('The plan that was built does not pass its own check.', 'Report this as a defect of the twin builder.')
    'parameters-invalid'       = @('The parameters of the template could not be built from the plan.', 'Report this as a defect of the twin builder.')
}

function Get-ContextText {
    # A text member of the context, or an empty text.
    param([Parameter(Mandatory)][string]$Name)

    $property = $Context.PSObject.Properties[$Name]
    if ($null -ne $property -and $property.Value -is [string]) { return $property.Value }
    ''
}

function Get-Refusal {
    # A refusal as the module keeps it: the Reason of the result, the Detail token (shown only in the row of the pre-flight) and the name of the key at fault, when there is one.
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail, [string]$Key = '')

    [pscustomobject][ordered]@{ Reason = $Reason; Detail = $Detail; Key = $Key }
}

function Get-RefusalId {
    # The id of the failing row and the Reason of the result: the one token that the pre-flight and the body agree on. A region that is not valid is its own prerequisite.
    param([Parameter(Mandatory)][pscustomobject]$Refusal)

    if ($Refusal.Reason -ceq 'customer-config' -and $Refusal.Detail -ceq 'region') { return 'region' }
    $Refusal.Reason
}

function Get-RowKind {
    param([Parameter(Mandatory)][string]$Id)

    switch -CaseSensitive ($Id) {
        'region' { 'region' }
        'key-access' { 'rbac' }
        'engine-error' { 'tool' }
        default { 'customer-config' }
    }
}

function Get-RefusalRow {
    param([Parameter(Mandatory)][pscustomobject]$Refusal)

    $id = Get-RefusalId -Refusal $Refusal
    $entry = @('The twin cannot be built from this run.', 'Check the options, the source topology and the twin group of the run.')
    if ($text.ContainsKey($Refusal.Detail)) { $entry = $text[$Refusal.Detail] }
    $message = $entry[0]
    if ($Refusal.Key.Length -gt 0) { $message = '{0} Key: {1}.' -f $message, $Refusal.Key }
    [pscustomobject][ordered]@{ id = $id; ok = $false; kind = (Get-RowKind -Id $id); message = $message; remediation = $entry[1] }
}

function Read-SourceTopology {
    # {Detail, Topology}: Detail is topology-missing or topology-invalid, else $null.
    $artifactsDir = Get-ContextText -Name 'ArtifactsDir'
    $path = ''
    if ($artifactsDir.Length -gt 0) { $path = [System.IO.Path]::Combine($artifactsDir, 'stage-modules', 'deploy', $topologyName) }
    if ($path.Length -eq 0 -or -not [System.IO.File]::Exists($path)) { return [pscustomobject]@{ Detail = 'topology-missing'; Topology = $null } }
    $valid = $false
    # Test-Json answers false for a process that has no time (its regular expressions have a time limit of 5 seconds), so a document that is refused is read again before it is called invalid.
    foreach ($attempt in 1..3) { if ((Test-SourceTopology -Path $path).Valid) { $valid = $true; break } }
    if (-not $valid) { return [pscustomobject]@{ Detail = 'topology-invalid'; Topology = $null } }
    [pscustomobject]@{ Detail = $null; Topology = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)) -Depth 30) }
}

function Get-GroupArgument {
    # The state that the NAME of the group allows, before any read: absent for the exact derived name, owned-by-run for a name that has an allowed prefix, else other with the Detail of the conflict.
    $state = 'absent'
    $detail = ''
    $verdict = $null
    # A run id that is not valid makes Test-TwinGroupName throw; New-TwinPlan then refuses the run id first, whatever state it is given.
    try { $verdict = Test-TwinGroupName -Name (Get-ContextText -Name 'TwinRg') -RunId (Get-ContextText -Name 'RunId') -SourceCellRg (Get-ContextText -Name 'SourceCellRg') }
    catch [System.ArgumentException] { $verdict = $null }
    if ($null -ne $verdict -and -not $verdict.Create) {
        if ($verdict.Adopt) { $state = 'owned-by-run' }
        else { $state = 'other'; $detail = [string]$verdict.Detail }
    }
    [pscustomobject]@{ State = $state; Detail = $detail }
}

function Get-PlanArgument {
    param([Parameter(Mandatory)][object]$Topology, [Parameter(Mandatory)][hashtable]$Option, [Parameter(Mandatory)][datetime]$Now, [Parameter(Mandatory)][string]$State, [string]$Detail = '', [string]$Flavor = 'handwritten')

    $argument = @{ Topology = $Topology; Context = $Context; Options = $Option; GroupState = $State; Now = $Now; Flavor = $Flavor }
    if ($Detail.Length -gt 0) { $argument['GroupDetail'] = $Detail }
    $argument
}

function Get-OfflineFact {
    # Everything that needs no read in Azure, in order: the options, the topology artifact, the name of the group and the plan for the state that the name allows. {Refusal, Topology, Plan, Group}.
    param([Parameter(Mandatory)][hashtable]$Option, [Parameter(Mandatory)][datetime]$Now)

    $fact = @{ Refusal = $null; Topology = $null; Plan = $null; Group = $null }
    $checked = Test-TwinBuilderOption -Options $Option
    if (-not $checked.Valid) { $fact['Refusal'] = Get-Refusal -Reason $checked.Reason -Detail $checked.Detail -Key ([string]$checked.Key); return [pscustomobject]$fact }
    $read = Read-SourceTopology
    if ($null -ne $read.Detail) { $fact['Refusal'] = Get-Refusal -Reason 'customer-config' -Detail $read.Detail; return [pscustomobject]$fact }
    $fact['Topology'] = $read.Topology
    $group = Get-GroupArgument
    $fact['Group'] = $group
    $planArgument = Get-PlanArgument -Topology $read.Topology -Option $Option -Now $Now -State $group.State -Detail $group.Detail
    $probe = New-TwinPlan @planArgument
    if ($probe.State -ceq 'unavailable') { $fact['Refusal'] = Get-Refusal -Reason $probe.Reason -Detail $probe.Detail -Key ([string]$probe.Key); return [pscustomobject]$fact }
    $fact['Plan'] = $probe.Plan
    [pscustomobject]$fact
}

function Test-LinuxShell {
    param([Parameter(Mandatory)][AllowNull()][object]$Plan)

    foreach ($shell in @($Plan.compute.shells)) { if ($shell.osFamily -ceq 'linux') { return $true } }
    $false
}

function Get-SshKeyRefusal {
    # $null when no Linux shell is planned or the key of the environment is acceptable, else the refusal. The key is read here and handed on; it is never written to any output.
    param([Parameter(Mandatory)][AllowNull()][object]$Plan)

    if (-not (Test-LinuxShell -Plan $Plan)) { return $null }
    if (Test-TwinSshPublicKey -Value ([System.Environment]::GetEnvironmentVariable($sshKeyVariable))) { return $null }
    Get-Refusal -Reason 'customer-config' -Detail 'ssh-key'
}

function Get-PreflightRow {
    param([Parameter(Mandatory)][hashtable]$Option)

    $fact = Get-OfflineFact -Option $Option -Now ([datetime]::UtcNow)
    $refusal = $fact.Refusal
    if ($null -eq $refusal) { $refusal = Get-SshKeyRefusal -Plan $fact.Plan }
    $failing = $null
    if ($null -ne $refusal) { $failing = Get-RefusalRow -Refusal $refusal }

    $check = @(
        @('customer-config', 'customer-config', 'The options, the source topology and the run are valid.'),
        @('region', 'region', 'The region of the run is a valid Azure region name.'),
        @('key-access', 'rbac', 'The administrator credential of a Windows shell is a Key Vault reference, or no Windows shell is planned.')
    )
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $check) {
        if ($null -ne $failing -and $failing.id -ceq $entry[0]) { $rows.Add($failing); return , $rows.ToArray() }
        $rows.Add([pscustomobject][ordered]@{ id = $entry[0]; ok = $true; kind = $entry[1]; message = $entry[2] })
    }
    if ($null -ne $failing) { $rows.Add($failing) }
    , $rows.ToArray()
}

if ($Preflight) {
    try {
        # Assigned and then written: the rows leave one by one, and an array that a function returned whole would leave as one object.
        $row = Get-PreflightRow -Option $Options
    }
    catch {
        # A .NET method that fails reaches here wrapped by PowerShell: the type of what failed is the more useful name.
        $failure = $_.Exception
        if ($failure -is [System.Management.Automation.MethodInvocationException] -and $null -ne $failure.InnerException) { $failure = $failure.InnerException }
        $row = @([pscustomobject][ordered]@{ id = 'engine-error'; ok = $false; kind = 'tool'; message = $failure.GetType().Name })
    }
    $row
    return
}

$now = [datetime]::UtcNow
$identity = @{ Stage = 'deploy'; ModuleId = $moduleId; ModuleClass = 'twin-builder'; Maturity = 'ga'; Source = @('source-topology'); StartedAt = $now }
$artifactsDir = Get-ContextText -Name 'ArtifactsDir'

# A refusal leaves no plan and no parameters behind, and neither does a run that stops early: what an earlier run left in the folder goes first.
if ($artifactsDir.Length -gt 0) {
    foreach ($name in @($planName, $parametersName)) {
        $stale = [System.IO.Path]::Combine($artifactsDir, 'stage-modules', 'deploy', $name)
        if ([System.IO.File]::Exists($stale)) { Remove-Item -LiteralPath $stale -Force }
    }
}

$unavailable = {
    param([pscustomobject]$Refusal)
    New-StageModuleResult @identity -CoverageState unavailable -Reason (Get-RefusalId -Refusal $Refusal)
}

$fact = Get-OfflineFact -Option $Options -Now $now
if ($null -ne $fact.Refusal) { return (& $unavailable $fact.Refusal) }
$sshRefusal = Get-SshKeyRefusal -Plan $fact.Plan
if ($null -ne $sshRefusal) { return (& $unavailable $sshRefusal) }

# The one read in Azure: the state of the twin group, and the decision of TwinStack.psm1 about it.
$twinGroup = Get-ContextText -Name 'TwinRg'
$subscription = Get-ContextText -Name 'SubscriptionId'
if (-not [regex]::IsMatch($subscription, '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z')) { return (& $unavailable (Get-Refusal -Reason 'customer-config' -Detail 'subscription')) }
try { $groupState = Get-TwinGroupState -Context $Context -SubscriptionId $subscription -Group $twinGroup }
catch {
    if ($_.Exception -isnot [TwinStackError]) { throw }
    return (& $unavailable (Get-Refusal -Reason 'twin-group-conflict' -Detail 'group-unreadable'))
}
$decision = Test-TwinGroupAdoptable -GroupState $groupState -RunId (Get-ContextText -Name 'RunId') -Group $twinGroup -SourceCellRg (Get-ContextText -Name 'SourceCellRg')
$state = 'other'
if ($decision.Mode -ceq 'create') { $state = 'absent' }
elseif ($decision.Mode -ceq 'adopt') { $state = 'owned-by-run' }

$detail = ''
if ($state -ceq 'other') { $detail = [string]$decision.Reason }
$planArgument = Get-PlanArgument -Topology $fact.Topology -Option $Options -Now $now -State $state -Detail $detail -Flavor (Get-TwinFlavor -Context $Context)
$built = New-TwinPlan @planArgument
if ($built.State -ceq 'unavailable') { return (& $unavailable (Get-Refusal -Reason $built.Reason -Detail $built.Detail -Key ([string]$built.Key))) }
if (-not (Test-TwinPlan -Plan $built.Plan).Valid) { return (& $unavailable (Get-Refusal -Reason 'engine-error' -Detail 'plan-invalid')) }

$parameterArgument = @{ Plan = $built.Plan }
if (Test-LinuxShell -Plan $built.Plan) { $parameterArgument['SshPublicKey'] = [System.Environment]::GetEnvironmentVariable($sshKeyVariable) }
$parameters = ConvertTo-TwinBicepParameters @parameterArgument
if ($parameters.State -ceq 'unavailable') { return (& $unavailable (Get-Refusal -Reason $parameters.Reason -Detail $parameters.Detail)) }

$folder = [System.IO.Path]::Combine($artifactsDir, 'stage-modules', 'deploy')
[void][System.IO.Directory]::CreateDirectory($folder)
[System.IO.File]::WriteAllText([System.IO.Path]::Combine($folder, $planName), (ConvertTo-ScanJson -InputObject $built.Plan -Depth 20) + "`n", $utf8)
[System.IO.File]::WriteAllText([System.IO.Path]::Combine($folder, $parametersName), (ConvertTo-ScanJson -InputObject $parameters.Parameters -Depth 20) + "`n", $utf8)

$scope = @{ unit = [string]$built.Scope.unit; total = [int]$built.Scope.total; inspected = [int]$built.Scope.inspected; skipped = 0; timedOut = 0; failed = 0 }
$result = @{ CoverageState = $built.State; Scope = $scope; ArtifactPath = "stage-modules/deploy/$planName" }
if ($built.State -ceq 'partial') { $result['Reason'] = $built.Reason }
New-StageModuleResult @identity @result
