#Requires -Version 7.4

<#
.SYNOPSIS
    Stage 1 v2: the build of the validation twin from the modules of the stage deploy, behind a flag. The existing path of stage-1-deploy.ps1 is not touched.

.DESCRIPTION
    The module follows the stage-result contract, the stage-descriptor contract and the manifest-extension contract.

    Test-TwinStackSelected says whether a call of stage-1-deploy.ps1 takes the v2 path: yes for an explicit -TwinMode Stack, no for an explicit -TwinMode Bicep, and otherwise yes only when the profile document
    holds an enabled twin-builder row. A document that cannot be read or does not resolve is a refusal that names the file, before any Azure call.

    Invoke-TwinStageV2 builds one StageContext (New-StageContext, never by hand) and runs the links of the chain through Invoke-StageModules, one call for each link with a one-row profile, in this order:
    topology-reader (or the recorded topology of -TopologyPath), avm-blocks, twin-builder, the check of the region, isolated-reip (phase plan), twin-guardrails, confidential-twin and template-derive, then the deploy:
    twin-stack, a read of the stack outputs, isolated-reip (phase observed) and drift-engine. The five links that the twin cannot exist without (the reader, the builder, both isolation checks and the stack) run
    whatever their rows say; the others run when their rows are enabled. A link that is unavailable, a plan whose isolation check finds a critical or high finding (or proves nothing), a profile whose gate fails, a
    region that is not the region of the run and a stack whose outputs disagree with the plan stop the chain, and the stage is Fail with the reason of the stop. A run that stops before its twin is complete leaves
    none: the stack refs that the context still holds are removed through the cleanup executor and its twin-stack handler (Invoke-RestoreCleanup, never a direct stack delete) and the teardown is checked, and a
    removal that fails is cleanup-failed with what is left. A twin that completed and is kept (a critical drift in gate mode) keeps its ref in data.cleanupRefs for its TTL, the drill-lifecycle group sweeper or an operator,
    because the driver never removes the twin.

    The flavor of the network is decided here and not by the profile alone: only the compile result passed of avm-blocks is a reason for the avm flavor, so the builder gets a manifest in which the avm-blocks
    row is not enabled unless the compile passed. twin-guardrails fills the guardrails member of the twin plan and the parameters deployGuardrails and guardrailPlan of the template; any state but complete
    means that the twin is built without guardrails, and the details say so. Under -WhatIf (or when the deploy is not confirmed) the chain stops after the guardrails and az deployment sub what-if: no stack, no
    ref and no artifact.

    The result is a New-StageResult object of stage 1 with the members ModuleResults, Coverage, Twin, CleanupRefs, Reason and Detail added. The artifact <ArtifactsDir>/stage-1-result.json (the file that
    Resolve-TwinContext of Stage 2 reads) has no scores and holds one result for each module id: isolated-reip ran twice and its artifact holds the observed result, while ModuleResults of the returned object
    holds both, the plan first. Azure is reached only through the modules of the chain, Invoke-TwinStackCli (the what-if), Read-TwinStack and Invoke-RestoreCleanup. The file holds no region, no group name and
    no subscription of its own: every one comes from the run.

    The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force on any import: a mock that a test installed on another module must survive, and a second load would replace a module that the others hold.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageProfile.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageOrchestrator.psm1')
Import-Module (Join-Path $PSScriptRoot 'RestoreProvider.psm1')
Import-Module (Join-Path $PSScriptRoot 'TopologyReader.psm1')
Import-Module (Join-Path $PSScriptRoot 'TwinBuilder.psm1')
Import-Module (Join-Path $PSScriptRoot 'TwinStack.psm1')
Import-Module (Join-Path $PSScriptRoot 'DrPipeline.Common.psm1')

if (-not ('TwinStageStop' -as [type])) {
    Add-Type -TypeDefinition @'
public class TwinStageStop : System.Exception {
    public string Reason { get; private set; }
    public string Detail { get; private set; }
    public TwinStageStop(string reason, string detail, string message) : base(message) { Reason = reason; Detail = detail; }
}
'@
}

$script:RepoRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', '..'))
$script:ShippedModuleRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'stage-modules', 'deploy'))
$script:SchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'stage-result.v2.schema.json'))
$script:ResultFile = 'stage-1-result.json'
$script:PlanFile = 'twin-builder.plan.json'
$script:ParameterFile = 'twin-builder.parameters.json'
$script:TopologyFile = 'topology-reader.topology.json'
$script:GuardrailFile = 'twin-guardrails.plan.json'
$script:AvmFile = 'avm-blocks.plan.json'
$script:PreviewModule = [string[]]@('avm-blocks', 'confidential-twin')
$script:SecretName = '(?i)password|secret|token|connectionstring|accountkey|sastoken'
$script:RunIdPattern = '^[a-z0-9][a-z0-9-]{0,39}\z'
$script:RegionPattern = '^[a-z][a-z0-9]{2,29}\z'
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)
$script:JsonOption = [System.Text.Json.JsonSerializerOptions]::new()
$script:JsonOption.WriteIndented = $true
$script:JsonOption.Encoder = [System.Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping

# ---- small readers ----

function Get-TwinStageMember {
    # A member of an object or a dictionary, or $null when it is not there (a strict-mode safe read).
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { if ($InputObject.Contains($Name)) { return $InputObject[$Name] } else { return $null } }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-TwinStageStop {
    # The typed stop that ends the chain: Reason is the token that the stage reports, Detail an optional second token (output-mismatch, group-name, ...).
    [CmdletBinding()]
    [OutputType([System.Exception])]
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Message, [string]$Detail = '')

    [TwinStageStop]::new($Reason, $Detail, $Message)
}

function Test-TwinStageEqual {
    # Ordinal text comparison, ignoring letter case only when asked: -eq and -ieq compare by culture and take a zero-width space or the Kelvin sign for an equal.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right, [switch]$IgnoreCase)

    if ($Left -isnot [string] -or $Right -isnot [string]) { return $false }
    $comparison = $(if ($IgnoreCase) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal })
    [string]::Equals($Left, $Right, $comparison)
}

function Write-TwinStageFile {
    # UTF-8 without a byte order mark, one line feed at the end; the folder is created.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Text)

    $folder = [System.IO.Path]::GetDirectoryName($Path)
    $null = [System.IO.Directory]::CreateDirectory($folder)
    $content = $(if ($Text.EndsWith("`n", [System.StringComparison]::Ordinal)) { $Text } else { $Text + "`n" })
    [System.IO.File]::WriteAllText($Path, $content, $script:Utf8)
}

function Get-TwinStageFolder {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$ArtifactsDir)

    [System.IO.Path]::Combine($ArtifactsDir, 'stage-modules', 'deploy')
}

# ---- the profile ----

function Get-TwinStageProfileRow {
    # The document of -StageProfilePath (a manifest, or a bare module map that ConvertTo-StageManifest wraps) and the rows of the stage deploy that Resolve-StageProfile makes of it: {Manifest, Row[]}.
    # A document that cannot be read, is no JSON object or does not resolve is the typed stop customer-config, and its message names the file (never its content).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyString()][string]$StageProfilePath, [Parameter(Mandatory)][string]$CellType, [AllowEmptyString()][string]$CatalogRoot)

    $manifest = [pscustomobject]@{}
    $leaf = ''
    if (-not [string]::IsNullOrWhiteSpace($StageProfilePath)) {
        $leaf = [System.IO.Path]::GetFileName($StageProfilePath)
        try { $manifest = ConvertTo-StageManifest -Path $StageProfilePath }
        catch {
            if ($_.Exception -isnot [StageManifestFormat]) { throw }
            throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'profile' -Message "The stage profile '$leaf' cannot be used: $($_.Exception.Message)")
        }
    }
    $arguments = @{ Manifest = $manifest; CellType = $CellType; Stage = 'deploy' }
    # The preview rule is read from the document before it resolves: the message of Resolve-StageProfile for a required preview module does not say that a preview module is opt-in.
    Assert-TwinStagePreviewProfile -Manifest $manifest
    if (-not [string]::IsNullOrWhiteSpace($CatalogRoot)) { $arguments['CatalogRoot'] = $CatalogRoot }
    try { $rows = @(Resolve-StageProfile @arguments) }
    catch {
        if (-not ([string]::Equals($_.FullyQualifiedErrorId, 'StageProfileInvalid', [System.StringComparison]::Ordinal) -or [string]::Equals($_.FullyQualifiedErrorId, 'StageCatalogInvalid', [System.StringComparison]::Ordinal))) { throw }
        $problem = $(if ($_.TargetObject -is [string[]]) { $_.TargetObject -join '; ' } else { $_.Exception.Message })
        $subject = $(if ($leaf.Length -gt 0) { "The stage profile '$leaf'" } else { 'The profile of the stage deploy' })
        throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'profile' -Message "$subject does not resolve: $problem")
    }
    [pscustomobject]@{ Manifest = $manifest; Row = $rows }
}

function Test-TwinStackSelected {
    <#
    .SYNOPSIS
        Whether a call of stage-1-deploy.ps1 takes the v2 path.

    .DESCRIPTION
        True for an explicit -TwinMode Stack and false for an explicit -TwinMode Bicep: the mode is read from the parameters that the caller bound, so pass it only when it was given. Otherwise the profile
        document is read and the answer is true only when its twin-builder row is enabled; no row, a disabled row and no profile path are false, which keeps the existing path of the driver. A
        document that cannot be read or does not resolve throws the typed TwinStageStop (Reason customer-config) before any Azure call; the message names the file.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [ValidateSet('Bicep', 'Stack', IgnoreCase = $false)][string]$TwinMode,
        [string]$StageProfilePath = '',
        [string]$CellType = 'validation-twin',
        [string]$CatalogRoot = ''
    )

    if ($PSBoundParameters.ContainsKey('TwinMode')) {
        if (Test-TwinStageEqual -Left $TwinMode -Right 'Stack') { return $true }
        if (Test-TwinStageEqual -Left $TwinMode -Right 'Bicep') { return $false }
    }
    if ([string]::IsNullOrWhiteSpace($StageProfilePath)) { return $false }
    $loaded = Get-TwinStageProfileRow -StageProfilePath $StageProfilePath -CellType $CellType -CatalogRoot $CatalogRoot
    foreach ($row in $loaded.Row) {
        if ((Test-TwinStageEqual -Left (Get-TwinStageMember -InputObject $row -Name 'id') -Right 'twin-builder') -and (Get-TwinStageMember -InputObject $row -Name 'enabled') -is [bool] -and (Get-TwinStageMember -InputObject $row -Name 'enabled')) { return $true }
    }
    $false
}

function Assert-TwinStagePreviewProfile {
    # A preview module is opt-in and never required, so a manifest entry that says required true for confidential-twin or avm-blocks is refused before any Azure call.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Manifest)

    $modules = Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject $Manifest -Name 'spec') -Name 'modules'
    foreach ($id in $script:PreviewModule) {
        $required = Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject $modules -Name $id) -Name 'required'
        if ($required -is [bool] -and $required) {
            throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'preview-required' -Message "The profile makes the preview module '$id' required. A preview module is opt-in and never required, so nothing was run.")
        }
    }
}

# ---- the run ----

function Get-TwinStageParameter {
    # The six parameters of the stage as plain values, checked before anything runs; a message never repeats a value.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Parameter)

    foreach ($name in 'SubscriptionId', 'Region', 'SourceCellRg', 'TwinRg', 'RunId') {
        if (-not $Parameter.ContainsKey($name) -or $Parameter[$name] -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Parameter[$name])) {
            throw (Get-TwinStageStop -Reason 'customer-config' -Detail ($name.ToLowerInvariant()) -Message "Stage 1 v2 needs the parameter $name.")
        }
    }
    if ([string]$Parameter['RunId'] -cnotmatch $script:RunIdPattern) {
        throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'run-id' -Message 'Stage 1 v2 needs a run id of 1 to 40 lower-case letters, digits and hyphens that starts with a letter or a digit; an orchestrated run always has one.')
    }
    if ([string]$Parameter['Region'] -cnotmatch $script:RegionPattern) {
        throw (Get-TwinStageStop -Reason 'region' -Detail 'region-name' -Message 'The region of the run is not a region name of 3 to 30 lower-case letters and digits.')
    }
    $ttl = 480
    if ($Parameter.ContainsKey('TtlMinutes') -and $null -ne $Parameter['TtlMinutes']) { $ttl = [int]$Parameter['TtlMinutes'] }
    [pscustomobject][ordered]@{
        SubscriptionId = [string]$Parameter['SubscriptionId']
        Region         = [string]$Parameter['Region']
        SourceCellRg   = [string]$Parameter['SourceCellRg']
        TwinRg         = [string]$Parameter['TwinRg']
        RunId          = [string]$Parameter['RunId']
        TtlMinutes     = $ttl
    }
}

function Resolve-TwinStageArtifactsDir {
    # -ArtifactsDir as a full path (a relative path is read against the location of the session) or, when none is given, artifacts/drill-pipeline of the repository as Stage 2 does.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$ArtifactsDir)

    if ([string]::IsNullOrWhiteSpace($ArtifactsDir)) { return [System.IO.Path]::Combine($script:RepoRoot, 'artifacts', 'drill-pipeline') }
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ArtifactsDir)
}

function Assert-TwinStageGroup {
    # The part of the group decision that needs no read (Test-TwinGroupName of TwinBuilder.psm1, which the builder module makes first too): the source group and a name that no state of the group accepts (create wants exactly
    # rg-forge-dt-16c-<RunId>, adopt wants an allowed prefix) are refused before any module runs, so that nothing reads a source group or a group that the twin may not touch. Whether the group exists, and so whether
    # create or adopt applies, needs the state of the group, which twin-builder reads and decides (twin-group-conflict).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Parameter)

    $verdict = Test-TwinGroupName -Name $Parameter.TwinRg -RunId $Parameter.RunId -SourceCellRg $Parameter.SourceCellRg
    if (-not $verdict.Create -and -not $verdict.Adopt) {
        throw (Get-TwinStageStop -Reason 'twin-group-conflict' -Detail ([string]$verdict.Detail) -Message "The twin resource group of the run cannot be used ($($verdict.Detail)), so nothing was run.")
    }
}

function New-TwinStageRun {
    # The state of one run: the checked parameters, the manifest and the rows, the one StageContext and the lists that the links fill. Nothing is read in Azure and nothing is written.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds the state of one run in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Option)

    $parameter = Get-TwinStageParameter -Parameter $Option['Parameter']
    $loaded = Get-TwinStageProfileRow -StageProfilePath ([string]$Option['StageProfilePath']) -CellType ([string]$Option['CellType']) -CatalogRoot ([string]$Option['CatalogRoot'])
    $production = Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject $loaded.Manifest -Name 'spec') -Name 'source') -Name 'production'
    if ($production -is [string] -and -not [string]::IsNullOrWhiteSpace($production)) {
        try { Assert-NotSourceCellRg -TwinRg $parameter.TwinRg -SourceCellRg $production }
        catch { throw (Get-TwinStageStop -Reason 'twin-group-conflict' -Detail 'source-group' -Message 'The twin group is the source group that the profile names (spec.source.production), and the twin is never built there.') }
    }
    Assert-TwinStageGroup -Parameter $parameter
    $artifactsDir = Resolve-TwinStageArtifactsDir -ArtifactsDir ([string]$Option['ArtifactsDir'])
    $placeholder = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "/subscriptions/$($parameter.SubscriptionId)/resourceGroups/$($parameter.TwinRg)/providers/Microsoft.Network/virtualNetworks/twin-placeholder" } } }
    try {
        $context = New-StageContext -Stage 'deploy' -RunId $parameter.RunId -SubscriptionId $parameter.SubscriptionId -Region $parameter.Region -SourceCellRg $parameter.SourceCellRg -TwinRg $parameter.TwinRg -CellType ([string]$Option['CellType']) -ArtifactsDir $artifactsDir -Manifest $loaded.Manifest -Stage1Result $placeholder -Extension @{ TtlMinutes = $parameter.TtlMinutes }
    }
    catch { throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'context' -Message "The context of the run cannot be built: $($_.Exception.Message)") }
    $row = @{}
    foreach ($item in $loaded.Row) { $row[[string]$item.id] = $item }
    $moduleRoot = [string]$Option['ModuleRoot']
    $shipped = [string]::Equals([System.IO.Path]::GetFullPath($moduleRoot).TrimEnd('\', '/'), $script:ShippedModuleRoot.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)
    [pscustomobject]@{
        Parameter    = $parameter
        Context      = $context
        Row          = $row
        ArtifactsDir = $artifactsDir
        ModuleRoot   = $moduleRoot
        RepoRoot     = [string]$Option['RepoRoot']
        TopologyPath = [string]$Option['TopologyPath']
        WhatIf       = [bool]$Option['WhatIf']
        Evidence     = $(if ($shipped) { 'live' } else { 'mock' })
        Link         = [System.Collections.Generic.List[object]]::new()
        Note         = [System.Collections.Generic.List[string]]::new()
        Flavor       = 'handwritten'
        Guardrail    = 'not-planned'
        Plan         = $null
        Twin         = $null
        Started      = [datetime]::UtcNow
        Stopwatch    = [System.Diagnostics.Stopwatch]::StartNew()
    }
}

# ---- the links ----

function Invoke-TwinStageLink {
    # One call of Invoke-StageModules with a one-row profile: the row of the module made enabled (the options may be overridden) and the stage context. The outcome is kept in order.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][string]$Id, [hashtable]$Option = @{})

    if (-not $Run.Row.ContainsKey($Id)) {
        throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'descriptor' -Message "The catalog has no descriptor for the module '$Id', so the chain cannot run it.")
    }
    $row = $Run.Row[$Id].PSObject.Copy()
    $options = @{}
    $given = Get-TwinStageMember -InputObject $row -Name 'options'
    if ($given -is [System.Collections.IDictionary]) { foreach ($key in $given.Keys) { $options[[string]$key] = $given[$key] } }
    foreach ($key in $Option.Keys) { $options[[string]$key] = $Option[$key] }
    $row.enabled = $true
    $row.options = $options
    $outcome = Invoke-StageModules -Stage 'deploy' -ModuleRoot $Run.ModuleRoot -Profile @($row) -Context $Run.Context
    $link = [pscustomobject]@{ Id = $Id; Result = @($outcome.results)[0]; Gate = $outcome.gate; Coverage = $outcome.coverage; Diagnostic = @($outcome.diagnostics) }
    $Run.Link.Add($link)
    $link
}

function Get-TwinStageResultText {
    # state(reason) of a module result, as the plan writes it: unavailable(role), partial(max-items), complete.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Link)

    $coverage = Get-TwinStageMember -InputObject $Link.Result -Name 'coverage'
    $state = [string](Get-TwinStageMember -InputObject $coverage -Name 'state')
    $reason = Get-TwinStageMember -InputObject $coverage -Name 'reason'
    if ($reason -is [string] -and $reason.Length -gt 0) { return "$state($reason)" }
    $state
}

function Get-TwinStageReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Link)

    $reason = Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject $Link.Result -Name 'coverage') -Name 'reason'
    if ($reason -is [string] -and $reason.Length -gt 0) { return $reason }
    'engine-error'
}

function Assert-TwinStageLink {
    # A link that the twin cannot exist without must have produced its output: unavailable, skipped and not-applicable stop the chain with the reason of the module. The gate of the row is judged too.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Link)

    $state = [string](Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject $Link.Result -Name 'coverage') -Name 'state')
    if ((Test-TwinStageEqual -Left $state -Right 'unavailable') -or (Test-TwinStageEqual -Left $state -Right 'skipped') -or (Test-TwinStageEqual -Left $state -Right 'not-applicable')) {
        $text = Get-TwinStageResultText -Link $Link
        throw (Get-TwinStageStop -Reason (Get-TwinStageReason -Link $Link) -Detail $Link.Id -Message "The module '$($Link.Id)' is $text, so the chain stops before anything more is deployed.")
    }
    Assert-TwinStageGate -Link $Link
}

function Assert-TwinStageGate {
    # What the profile asked for: a module in gate mode with a high or critical finding, or a required one that is incomplete, fails the stage (Get-StageGateOutcome through Invoke-StageModules).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Link)

    if ([string]::Equals([string]$Link.Gate.outcome, 'passed', [System.StringComparison]::Ordinal)) { return }
    throw (Get-TwinStageStop -Reason 'gate-failed' -Detail $Link.Id -Message "The profile fails the stage on the module '$($Link.Id)': $(@($Link.Gate.reasons) -join ', ').")
}

function Get-TwinStageBlockingFinding {
    # The high and critical findings of a result, as ids (a finding names no resource). Read it as @(Get-TwinStageBlockingFinding ...).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Link)

    foreach ($finding in @(Get-TwinStageMember -InputObject $Link.Result -Name 'findings')) {
        if ($null -eq $finding) { continue }
        $severity = Get-TwinStageMember -InputObject $finding -Name 'severity'
        if ((Test-TwinStageEqual -Left $severity -Right 'critical') -or (Test-TwinStageEqual -Left $severity -Right 'high')) { [string](Get-TwinStageMember -InputObject $finding -Name 'id') }
    }
}

function Read-TwinStageArtifact {
    # The text of a file that a module names in evidence.artifactPath, and only that file: the path must stay inside stage-modules/deploy of the artifacts folder and end in the expected name, so a stale
    # file of an earlier run, or a path that a module made up, is never read. $null when the result has no such path or the file is not there.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][pscustomobject]$Link, [Parameter(Mandatory)][string]$Name)

    $relative = Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject $Link.Result -Name 'evidence') -Name 'artifactPath'
    if ($relative -isnot [string] -or [string]::IsNullOrWhiteSpace($relative) -or [System.IO.Path]::IsPathRooted($relative)) { return $null }
    $folder = [System.IO.Path]::GetFullPath((Get-TwinStageFolder -ArtifactsDir $Run.ArtifactsDir)).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($Run.ArtifactsDir, $relative))
    if (-not $full.StartsWith($folder, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    if (-not (Test-TwinStageEqual -Left ([System.IO.Path]::GetFileName($full)) -Right $Name) -or -not [System.IO.File]::Exists($full)) { return $null }
    [System.IO.File]::ReadAllText($full)
}

# ---- the topology, the flavor, the plan ----

function Use-TwinStageTopology {
    # The reader, or the recorded topology of -TopologyPath: validated by Test-SourceTopology and copied to the path where the builder reads it, and the reader is skipped.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    if ([string]::IsNullOrWhiteSpace($Run.TopologyPath)) {
        Assert-TwinStageLink -Link (Invoke-TwinStageLink -Run $Run -Id 'topology-reader')
        return
    }
    $source = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Run.TopologyPath)
    if (-not [System.IO.File]::Exists($source)) { throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'topology-missing' -Message 'The recorded topology of -TopologyPath is not there.') }
    $valid = [bool](Test-SourceTopology -Path $source).Valid
    if (-not $valid) { throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'topology-invalid' -Message 'The recorded topology of -TopologyPath does not match the SourceTopology schema.') }
    $destination = [System.IO.Path]::Combine((Get-TwinStageFolder -ArtifactsDir $Run.ArtifactsDir), $script:TopologyFile)
    if (-not (Test-TwinStageEqual -Left ([System.IO.Path]::GetFullPath($source)) -Right ([System.IO.Path]::GetFullPath($destination)) -IgnoreCase)) {
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($destination))
        [System.IO.File]::Copy($source, $destination, $true)
    }
    $Run.Note.Add('the topology is the recorded one of -TopologyPath (the reader did not run)')
}

function Get-TwinStageManifestWithoutAvm {
    # A copy of the manifest in which the avm-blocks row is not enabled, so that the builder (Get-TwinFlavor reads the manifest and the CELL type alone) picks the handwritten flavor.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Manifest)

    $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Manifest -Depth 30) -Depth 30
    $spec = $copy.PSObject.Properties['spec']
    if ($null -eq $spec -or $spec.Value -isnot [pscustomobject]) { $copy | Add-Member -NotePropertyName 'spec' -NotePropertyValue ([pscustomobject]@{}) -Force }
    if ($null -eq $copy.spec.PSObject.Properties['modules'] -or $copy.spec.modules -isnot [pscustomobject]) { $copy.spec | Add-Member -NotePropertyName 'modules' -NotePropertyValue ([pscustomobject]@{}) -Force }
    $copy.spec.modules | Add-Member -NotePropertyName 'avm-blocks' -NotePropertyValue ([pscustomobject]@{ enabled = $false }) -Force
    $copy
}

function Invoke-TwinStageFlavor {
    # avm-blocks runs first when its row is enabled. Only a compile of passed is a reason for the avm flavor: in every other case the builder gets a manifest in which the row is not enabled.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $row = $Run.Row['avm-blocks']
    if ($null -eq $row -or -not [bool](Get-TwinStageMember -InputObject $row -Name 'enabled')) { return }
    $link = Invoke-TwinStageLink -Run $Run -Id 'avm-blocks'
    Assert-TwinStageGate -Link $link
    $compile = ''
    $text = Read-TwinStageArtifact -Run $Run -Link $link -Name $script:AvmFile
    if ($null -ne $text) {
        try { $compile = [string](Get-TwinStageMember -InputObject (ConvertFrom-Json -InputObject $text) -Name 'compile') }
        catch { $compile = '' }
    }
    $state = [string](Get-TwinStageMember -InputObject $link.Result.coverage -Name 'state')
    if ((Test-TwinStageEqual -Left $state -Right 'complete') -and (Test-TwinStageEqual -Left $compile -Right 'passed')) { $Run.Flavor = 'avm'; return }
    $Run.Context.Manifest = Get-TwinStageManifestWithoutAvm -Manifest $Run.Context.Manifest
    $Run.Note.Add("the avm flavor was not used (avm-blocks: $(Get-TwinStageResultText -Link $link), compile: $(if ($compile.Length -gt 0) { $compile } else { 'unknown' }))")
}

function Get-TwinStageParameterText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $path = [System.IO.Path]::Combine((Get-TwinStageFolder -ArtifactsDir $Run.ArtifactsDir), $script:ParameterFile)
    if (-not [System.IO.File]::Exists($path)) { throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'plan-missing' -Message 'The parameters file of the twin builder is not there.') }
    [System.IO.File]::ReadAllText($path)
}

function Test-TwinStageRegion {
    # the region of the plan and the location of the parameters file are the region of the run, which the caller took from the settings of the environment; any other is unavailable(region) before the what-if and
    # before any stack call. The static parameters file of the existing Bicep twin is never read here.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    try { $plan = Read-TwinBuilderPlan -ArtifactsDir $Run.ArtifactsDir }
    catch {
        if ($_.Exception -isnot [TwinStackError]) { throw }
        throw (Get-TwinStageStop -Reason 'customer-config' -Detail ([string]$_.Exception.Detail) -Message "The twin plan cannot be read ($($_.Exception.Detail)).")
    }
    $Run.Plan = $plan
    $location = $null
    try { $location = [string](Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject (ConvertFrom-Json -InputObject (Get-TwinStageParameterText -Run $Run)) -Name 'parameters') -Name 'location') -Name 'value') }
    catch [System.ArgumentException] { $location = $null }
    if (-not (Test-TwinStageEqual -Left $plan.Region -Right $Run.Parameter.Region) -or -not (Test-TwinStageEqual -Left $location -Right $Run.Parameter.Region)) {
        throw (Get-TwinStageStop -Reason 'region' -Detail 'plan-region' -Message 'The region of the twin plan or of its parameters file is not the region of the run, so nothing is sent to Azure.')
    }
}

# ---- the guardrails ----

function Find-TwinStageSecretName {
    # Adds to -Found the member names of a JSON node (at every depth) that the secret-name rule of twin-plan.schema.json refuses.
    [CmdletBinding()]
    param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node, [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Found)

    if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
        foreach ($pair in $Node) {
            if ([regex]::IsMatch($pair.Key, $script:SecretName)) { $Found.Add($pair.Key) }
            Find-TwinStageSecretName -Node $pair.Value -Found $Found
        }
    }
    elseif ($Node -is [System.Text.Json.Nodes.JsonArray]) {
        foreach ($item in $Node) { Find-TwinStageSecretName -Node $item -Found $Found }
    }
}

function Merge-TwinStageGuardrail {
    # The plan of the guardrails goes where the template reads it: the guardrails member of the twin plan (which must still pass Test-TwinPlan), and the parameters deployGuardrails and guardrailPlan
    # (the whole plan object) of the parameters file. The files are edited as JSON text so that no value is rewritten (a date text stays a text).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][string]$GuardrailText)

    try { $guardrail = [System.Text.Json.Nodes.JsonNode]::Parse($GuardrailText) }
    catch { throw (Get-TwinStageStop -Reason 'engine-error' -Detail 'guardrail-plan' -Message 'The plan of the guardrails is not JSON.') }
    if ($guardrail -isnot [System.Text.Json.Nodes.JsonObject]) { throw (Get-TwinStageStop -Reason 'engine-error' -Detail 'guardrail-plan' -Message 'The plan of the guardrails is not a JSON object.') }
    $secret = [System.Collections.Generic.List[string]]::new()
    Find-TwinStageSecretName -Node $guardrail -Found $secret
    if ($secret.Count -gt 0) {
        throw (Get-TwinStageStop -Reason 'customer-config' -Detail 'secret-name' -Message 'The plan of the guardrails holds a member whose name says password, secret, token or key, so it is not written to the parameters of the template.')
    }
    $folder = Get-TwinStageFolder -ArtifactsDir $Run.ArtifactsDir
    $planPath = [System.IO.Path]::Combine($folder, $script:PlanFile)
    $parameterPath = [System.IO.Path]::Combine($folder, $script:ParameterFile)
    $plan = [System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText($planPath))
    $plan['guardrails'] = $guardrail.DeepClone()
    $planText = $plan.ToJsonString($script:JsonOption)
    if (-not (Test-TwinPlan -Json $planText).Valid) { throw (Get-TwinStageStop -Reason 'engine-error' -Detail 'plan-invalid' -Message 'The twin plan with the guardrails does not pass its own check.') }
    $parameters = [System.Text.Json.Nodes.JsonNode]::Parse([System.IO.File]::ReadAllText($parameterPath))
    $parameters['parameters']['deployGuardrails'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"value": true}')
    $wrapper = [System.Text.Json.Nodes.JsonObject]::new()
    $wrapper['value'] = $guardrail.DeepClone()
    $parameters['parameters']['guardrailPlan'] = $wrapper
    Write-TwinStageFile -Path $planPath -Text $planText
    Write-TwinStageFile -Path $parameterPath -Text ($parameters.ToJsonString($script:JsonOption))
}

function Invoke-TwinStageGuardrail {
    # twin-guardrails runs when its row is enabled. complete: the plan is merged and the template deploys the guardrails. Anything else, unavailable(role) first: the twin is built without guardrails, and
    # the details say so. A profile that makes the module required and gate has its stage fail (Assert-TwinStageGate).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $row = $Run.Row['twin-guardrails']
    if ($null -eq $row -or -not [bool](Get-TwinStageMember -InputObject $row -Name 'enabled')) { return }
    $link = Invoke-TwinStageLink -Run $Run -Id 'twin-guardrails'
    Assert-TwinStageGate -Link $link
    $state = [string](Get-TwinStageMember -InputObject $link.Result.coverage -Name 'state')
    $text = $null
    if (Test-TwinStageEqual -Left $state -Right 'complete') { $text = Read-TwinStageArtifact -Run $Run -Link $link -Name $script:GuardrailFile }
    if ($null -eq $text) {
        $Run.Guardrail = "unavailable($(Get-TwinStageReason -Link $link))"
        $Run.Note.Add("the twin is built without guardrails (twin-guardrails: $(Get-TwinStageResultText -Link $link))")
        return
    }
    Merge-TwinStageGuardrail -Run $Run -GuardrailText $text
    $Run.Guardrail = 'deployed'
}

function Invoke-TwinStageExtra {
    # confidential-twin (preview) and template-derive (best effort) run when their rows are enabled and are recorded; nothing in the twin-fidelity group reads what they write, and only the gate that the profile asked for can stop the stage.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    foreach ($id in 'confidential-twin', 'template-derive') {
        $row = $Run.Row[$id]
        if ($null -eq $row -or -not [bool](Get-TwinStageMember -InputObject $row -Name 'enabled')) { continue }
        Assert-TwinStageGate -Link (Invoke-TwinStageLink -Run $Run -Id $id)
    }
}

# ---- the isolation checks ----

function Invoke-TwinStageIsolation {
    # isolated-reip with the option phase: plan (before the deploy) or observed (after it). Returns {Proven, Link, Finding}. Only a complete result without a high or critical finding proves isolation: anything else proves nothing.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][ValidateSet('plan', 'observed', IgnoreCase = $false)][string]$Phase)

    $link = Invoke-TwinStageLink -Run $Run -Id 'isolated-reip' -Option @{ phase = $Phase }
    $state = [string](Get-TwinStageMember -InputObject $link.Result.coverage -Name 'state')
    $finding = @(Get-TwinStageBlockingFinding -Link $link)
    [pscustomobject]@{ Proven = ((Test-TwinStageEqual -Left $state -Right 'complete') -and $finding.Count -eq 0); Link = $link; Finding = $finding }
}

# ---- the stack ----

function Get-TwinStageStackPlan {
    # The argument arrays of the stack create and of its what-if, over the plan that the builder wrote: the twin-stack module does the same on its own for the create.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $plan = $Run.Plan
    $repoRoot = $script:RepoRoot
    if (-not [string]::IsNullOrWhiteSpace($Run.RepoRoot)) { $repoRoot = $Run.RepoRoot }
    try {
        $template = Get-TwinStackTemplatePath -RepoRoot $repoRoot
        New-TwinStackPlan -RunId $Run.Parameter.RunId -GroupName $plan.GroupName -GroupMode $plan.GroupMode -Region $plan.Region -TemplateFile $template -ParametersFile $plan.ParametersFile -Tag (ConvertTo-TwinRunTag -Tag $plan.Tag)
    }
    catch {
        if ($_.Exception -isnot [TwinStackError]) { throw }
        throw (Get-TwinStageStop -Reason ([string]$_.Exception.Reason) -Detail ([string]$_.Exception.Detail) -Message "The stack plan is refused ($($_.Exception.Detail)).")
    }
}

function Invoke-TwinStageWhatIf {
    # -WhatIf: az deployment sub what-if of the stack template and nothing else; no stack is created and no ref is recorded.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $stackPlan = Get-TwinStageStackPlan -Run $Run
    try { $answer = Invoke-TwinStackCli -Operation 'whatif' -Arguments ([string[]](@($stackPlan.WhatIfArguments) + @('--subscription', [string]$Run.Context.SubscriptionId))) }
    catch {
        if ($_.Exception -isnot [TwinStackError]) { throw }
        throw (Get-TwinStageStop -Reason ([string]$_.Exception.Reason) -Detail ([string]$_.Exception.Detail) -Message "The what-if call is refused ($($_.Exception.Detail)).")
    }
    if ($answer.ExitCode -ne 0) {
        throw (Get-TwinStageStop -Reason 'deploy-failed' -Detail 'whatif' -Message "az deployment sub what-if failed (exit code $($answer.ExitCode)): $($answer.Output)")
    }
    $answer
}

function Get-TwinStageOutput {
    # The stack outputs groupName and vnetId of the completed stack (one GET of the stack by its exact name), checked against the plan: the group is the plan's group and the network lies in it. $null when they disagree.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $stackName = Get-TwinStackName -RunId $Run.Parameter.RunId
    $read = Read-TwinStack -Context $Run.Context -SubscriptionId ([string]$Run.Context.SubscriptionId) -StackName $stackName
    if (-not (Test-TwinStageEqual -Left $read.State -Right 'present')) { return $null }
    $output = Get-TwinStackOutput -Stack $read.Stack
    $group = $output['groupName']
    $vnet = $output['vnetId']
    if (-not (Test-TwinStageEqual -Left $group -Right $Run.Plan.GroupName -IgnoreCase)) { return $null }
    $pattern = '^/subscriptions/' + [regex]::Escape([string]$Run.Context.SubscriptionId) + '/resourcegroups/' + [regex]::Escape([string]$Run.Plan.GroupName) + '/providers/microsoft\.network/virtualnetworks/[A-Za-z0-9_.-]{1,80}\z'
    if ($vnet -isnot [string] -or -not [regex]::IsMatch($vnet, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    [pscustomobject]@{ GroupName = [string]$group; VnetId = [string]$vnet; StackName = $stackName }
}

function Invoke-TwinStageCleanup {
    # A build that did not complete is removed at once through the cleanup executor and the twin-stack handler (never a direct stack delete), and the teardown is checked. The refs that the executor removed or
    # found gone leave Context.Restore.CleanupRefs. Returns {Ok, Failed, Residual}.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $restore = $Run.Context.Restore
    $refs = @(@($restore.CleanupRefs) | Where-Object { $null -ne $_ -and [string]::Equals([string](Get-TwinStageMember -InputObject $_ -Name 'kind'), 'twin-stack', [System.StringComparison]::Ordinal) })
    if ($refs.Count -eq 0) { return [pscustomobject]@{ Ok = $true; Failed = [string[]]@(); Residual = [string[]]@() } }
    $answer = Invoke-RestoreCleanup -CleanupRefs $refs -Context $Run.Context -Confirm:$false
    $gone = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in (@($answer.removed) + @($answer.skipped))) { if ($null -ne $entry) { $null = $gone.Add([string](Get-TwinStageMember -InputObject $entry -Name 'resourceId')) } }
    $kept = [System.Collections.Generic.List[object]]::new()
    foreach ($ref in @($restore.CleanupRefs)) { if ($null -ne $ref -and -not $gone.Contains([string](Get-TwinStageMember -InputObject $ref -Name 'resourceId'))) { $kept.Add($ref) } }
    $restore.CleanupRefs = [object[]]$kept.ToArray()
    $teardown = Test-TwinTeardown -Context $Run.Context -RunId $Run.Parameter.RunId -Group ([string]$Run.Plan.GroupName) -GroupMode ([string]$Run.Plan.GroupMode)
    $failed = [string[]]@(@($answer.failed) | ForEach-Object { [string](Get-TwinStageMember -InputObject $_ -Name 'reason') })
    [pscustomobject]@{ Ok = (@($answer.failed).Count -eq 0 -and [bool]$teardown.ok); Failed = $failed; Residual = [string[]]@($teardown.residual) }
}

function Invoke-TwinStageUnwind {
    # A run that stops before its twin is complete leaves no twin behind: the stack refs that the context still holds are removed through the cleanup executor and the teardown is checked, and the reason says so. A twin that was
    # built and kept (a critical drift in gate mode) keeps its refs, and so does a run under -WhatIf (it created nothing). A removal that fails is cleanup-failed and says what is left. Returns {Reason, Detail, Message}.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][string]$Reason, [AllowEmptyString()][string]$Detail, [Parameter(Mandatory)][string]$Message)

    $unchanged = [pscustomobject]@{ Reason = $Reason; Detail = $Detail; Message = $Message }
    if ($null -ne $Run.Twin -or $Run.WhatIf) { return $unchanged }
    $refs = @(@($Run.Context.Restore.CleanupRefs) | Where-Object { $null -ne $_ -and [string]::Equals([string](Get-TwinStageMember -InputObject $_ -Name 'kind'), 'twin-stack', [System.StringComparison]::Ordinal) })
    if ($refs.Count -eq 0) { return $unchanged }
    try { $cleanup = Invoke-TwinStageCleanup -Run $Run }
    catch { $cleanup = [pscustomobject]@{ Ok = $false; Failed = [string[]]@('cleanup-error'); Residual = [string[]]@() } }
    if ($cleanup.Ok) { return [pscustomobject]@{ Reason = $Reason; Detail = $Detail; Message = "$Message The twin was removed through the cleanup executor and the teardown was checked." } }
    $left = "The removal failed ($($cleanup.Failed -join ', ')) and the teardown left $(@($cleanup.Residual).Count) resource(s): remove the stack of run $($Run.Parameter.RunId) with Invoke-TwinStackTeardown.ps1."
    [pscustomobject]@{ Reason = 'cleanup-failed'; Detail = $Reason; Message = "$Message $left" }
}

function Invoke-TwinStageDeploy {
    # The deploy and what follows it: the stack through its module, its outputs checked against the plan, the isolation of the deployed group and then the drift. The twin is complete (and Run.Twin set) only when the outputs
    # agree and the isolation of the deployed group is proven; a stop before that is unwound by the caller (Invoke-TwinStageUnwind).
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    Assert-TwinStageLink -Link (Invoke-TwinStageLink -Run $Run -Id 'twin-stack')
    $output = Get-TwinStageOutput -Run $Run
    if ($null -eq $output) {
        throw (Get-TwinStageStop -Reason 'deploy-failed' -Detail 'output-mismatch' -Message 'The stack outputs groupName and vnetId are missing or do not agree with the twin plan, so the build did not complete.')
    }
    $observed = Invoke-TwinStageIsolation -Run $Run -Phase 'observed'
    if (-not $observed.Proven) {
        $why = $(if ($observed.Finding.Count -gt 0) { "findings: $($observed.Finding -join ', ')" } else { Get-TwinStageResultText -Link $observed.Link })
        throw (Get-TwinStageStop -Reason 'isolation-failed' -Detail 'observed' -Message "The isolation of the deployed twin is not proven ($why), so the build did not complete.")
    }
    $Run.Twin = [pscustomobject][ordered]@{ ResourceGroup = $output.GroupName; VnetId = $output.VnetId; Region = $Run.Parameter.Region; StackName = $output.StackName; GroupMode = [string]$Run.Plan.GroupMode }
    $row = $Run.Row['drift-engine']
    if ($null -ne $row -and [bool](Get-TwinStageMember -InputObject $row -Name 'enabled')) {
        Assert-TwinStageGate -Link (Invoke-TwinStageLink -Run $Run -Id 'drift-engine')
    }
}

# ---- the result ----

function Get-TwinStageResultList {
    # The module results of the run, in the order that they ran (both isolation results, the plan first). Read it as @(Get-TwinStageResultList ...).
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    foreach ($link in $Run.Link) { $link.Result }
}

function Get-TwinStageArtifactResult {
    # One result for each module id, the last one that ran (so the observed isolation), in id order (ordinal): a reader of the artifact refuses the same id twice. Read it as @(Get-TwinStageArtifactResult ...).
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $byId = [System.Collections.Generic.SortedDictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($result in @(Get-TwinStageResultList -Run $Run)) { $byId[[string](Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject $result -Name 'module') -Name 'id')] = $result }
    foreach ($result in $byId.Values) { $result }
}

function Get-TwinStageCoverage {
    # The stageCoverage of the artifact: the mean fraction of the results, and the union of the lists of the calls (recommended, incomplete, requiredIncomplete), each in id order.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $list = @{ recommended = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal); incomplete = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal); requiredIncomplete = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal) }
    foreach ($row in $Run.Row.Values) { if ((Get-TwinStageMember -InputObject $row -Name 'recommended') -is [bool] -and (Get-TwinStageMember -InputObject $row -Name 'recommended')) { $null = $list['recommended'].Add([string]$row.id) } }
    foreach ($link in $Run.Link) {
        foreach ($name in 'incomplete', 'requiredIncomplete') { foreach ($id in @(Get-TwinStageMember -InputObject $link.Coverage -Name $name)) { $null = $list[$name].Add([string]$id) } }
    }
    $fraction = 0.0
    $results = @(Get-TwinStageArtifactResult -Run $Run)
    if ($results.Count -gt 0) {
        $sum = 0.0
        foreach ($result in $results) { $value = Get-TwinStageMember -InputObject (Get-TwinStageMember -InputObject $result -Name 'coverage') -Name 'fraction'; if ($null -ne $value) { $sum += [double]$value } }
        $fraction = [math]::Round($sum / $results.Count, 4)
    }
    [pscustomobject][ordered]@{
        fraction           = $fraction
        recommended        = [string[]]@($list['recommended'])
        incomplete         = [string[]]@($list['incomplete'])
        requiredIncomplete = [string[]]@($list['requiredIncomplete'])
    }
}

function Write-TwinStageArtifact {
    # <ArtifactsDir>/stage-1-result.json, written after it has proved that it matches stage-result.v2.schema.json (a schema that accepts an empty object is refused first, because Test-Json says yes to every
    # input when it cannot parse its schema), next to its place and moved there. No scores: a v2 artifact moves no score by itself.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][bool]$Succeeded, [Parameter(Mandatory)][AllowEmptyString()][string]$Reason, [Parameter(Mandatory)][AllowEmptyString()][string]$Detail)

    $schemaText = [System.IO.File]::ReadAllText($script:SchemaPath, [System.Text.UTF8Encoding]::new($false, $true))
    if (Test-Json -Json '{}' -Schema $schemaText -ErrorAction SilentlyContinue) { throw 'The schema stage-result.v2.schema.json accepts an empty object, so it cannot be trusted.' }
    $data = [ordered]@{ cleanupRefs = [object[]]@($Run.Context.Restore.CleanupRefs); flavor = $Run.Flavor; guardrails = $Run.Guardrail }
    if ($null -ne $Run.Twin) {
        $data['twin'] = [pscustomobject][ordered]@{ resourceGroup = $Run.Twin.ResourceGroup; vnetId = $Run.Twin.VnetId; region = $Run.Twin.Region; stackName = $Run.Twin.StackName; groupMode = $Run.Twin.GroupMode }
    }
    if (-not $Succeeded) { $data['reason'] = $Reason; $data['detail'] = $Detail }
    $artifact = [pscustomobject][ordered]@{
        schemaVersion = '2.0'
        runId         = $Run.Parameter.RunId
        evidence      = $Run.Evidence
        stage         = 1
        status        = $(if ($Succeeded) { 'success' } else { 'failure' })
        timestamp     = $Run.Started.ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', [System.Globalization.CultureInfo]::InvariantCulture)
        durationMs    = [math]::Round($Run.Stopwatch.Elapsed.TotalMilliseconds, 3)
        data          = [pscustomobject]$data
        moduleResults = [object[]]@(Get-TwinStageArtifactResult -Run $Run)
        coverage      = (Get-TwinStageCoverage -Run $Run)
    }
    $json = ConvertTo-ScanJson -InputObject $artifact -Depth 20
    $errors = @()
    if (-not (Test-Json -Json $json -Schema $schemaText -ErrorAction SilentlyContinue -ErrorVariable errors)) {
        $problem = 'it does not match the schema'
        if (@($errors).Count -gt 0) { $problem = [regex]::Replace($errors[0].Exception.Message, '^The JSON is not valid with the schema: ', '') }
        throw "The stage 1 result does not match stage-result.v2.schema.json: $problem"
    }
    $path = [System.IO.Path]::Combine($Run.ArtifactsDir, $script:ResultFile)
    $null = [System.IO.Directory]::CreateDirectory($Run.ArtifactsDir)
    $temporary = [System.IO.Path]::Combine($Run.ArtifactsDir, ('.stage-1-result-' + [guid]::NewGuid().ToString('N') + '.tmp'))
    try {
        [System.IO.File]::WriteAllText($temporary, $json + [System.Environment]::NewLine, $script:Utf8)
        [System.IO.File]::Move($temporary, $path, $true)
    }
    catch {
        [System.IO.File]::Delete($temporary)
        throw
    }
}

function Complete-TwinStage {
    # The stage result (New-StageResult of stage 1) with ModuleResults, Coverage, Twin, CleanupRefs, Reason and Detail, after the artifact is written (never under -WhatIf). A twin that exists and whose artifact
    # cannot be written is named with its refs, so that nobody has to look for it.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][bool]$Succeeded, [string]$Details = '', [string]$ErrorMessage = '', [string]$Reason = '', [string]$Detail = '')

    $message = $ErrorMessage
    $status = $(if ($Succeeded) { 'Pass' } else { 'Fail' })
    if (-not $Run.WhatIf -and $Run.Link.Count -gt 0) {
        try { Write-TwinStageArtifact -Run $Run -Succeeded $Succeeded -Reason $Reason -Detail $Detail }
        catch {
            $left = @(@($Run.Context.Restore.CleanupRefs) | ForEach-Object { ConvertTo-Json -InputObject $_ -Compress -Depth 4 })
            $message = "$message The stage 1 result could not be written: $($_.Exception.Message)"
            if ($left.Count -gt 0) { $message = "$message The build left these cleanup refs: $($left -join '; ')." }
            $status = 'Fail'
            $Succeeded = $false
        }
    }
    $Run.Stopwatch.Stop()
    $result = New-StageResult -StageName 'deploy' -StageNumber 1 -Status $status -DurationMs $Run.Stopwatch.Elapsed.TotalMilliseconds -RunId $Run.Parameter.RunId -Details $(if ($Succeeded) { $Details } else { '' }) -ErrorMessage $(if ($Succeeded) { '' } else { $message.Trim() }) -Evidence $Run.Evidence
    $twin = $null
    if ($null -ne $Run.Twin) { $twin = [pscustomobject][ordered]@{ ResourceGroup = $Run.Twin.ResourceGroup; VnetId = $Run.Twin.VnetId; Region = $Run.Twin.Region; StackName = $Run.Twin.StackName; GroupMode = $Run.Twin.GroupMode } }
    Add-Member -InputObject $result -NotePropertyName 'ModuleResults' -NotePropertyValue ([object[]]@(Get-TwinStageResultList -Run $Run)) -Force
    Add-Member -InputObject $result -NotePropertyName 'Coverage' -NotePropertyValue (Get-TwinStageCoverage -Run $Run) -Force
    Add-Member -InputObject $result -NotePropertyName 'Twin' -NotePropertyValue $twin -Force
    Add-Member -InputObject $result -NotePropertyName 'CleanupRefs' -NotePropertyValue ([object[]]@($Run.Context.Restore.CleanupRefs)) -Force
    Add-Member -InputObject $result -NotePropertyName 'Reason' -NotePropertyValue $Reason -Force
    Add-Member -InputObject $result -NotePropertyName 'Detail' -NotePropertyValue $Detail -Force
    $result
}

function New-TwinStageRefusal {
    # A stage result for a refusal before a run existed (the profile, a parameter, the context): Fail with the reason, no module result and no artifact.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a result object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Parameter, [Parameter(Mandatory)][string]$Message, [Parameter(Mandatory)][string]$Reason, [string]$Detail = '', [Parameter(Mandatory)][System.Diagnostics.Stopwatch]$Stopwatch)

    $Stopwatch.Stop()
    $runId = $(if ($Parameter.ContainsKey('RunId') -and $Parameter['RunId'] -is [string]) { [string]$Parameter['RunId'] } else { '' })
    $result = New-StageResult -StageName 'deploy' -StageNumber 1 -Status 'Fail' -DurationMs $Stopwatch.Elapsed.TotalMilliseconds -RunId $runId -ErrorMessage $Message
    foreach ($name in 'ModuleResults', 'CleanupRefs') { Add-Member -InputObject $result -NotePropertyName $name -NotePropertyValue ([object[]]@()) -Force }
    Add-Member -InputObject $result -NotePropertyName 'Coverage' -NotePropertyValue ([pscustomobject][ordered]@{ fraction = 0.0; recommended = [string[]]@(); incomplete = [string[]]@(); requiredIncomplete = [string[]]@() }) -Force
    Add-Member -InputObject $result -NotePropertyName 'Twin' -NotePropertyValue $null -Force
    Add-Member -InputObject $result -NotePropertyName 'Reason' -NotePropertyValue $Reason -Force
    Add-Member -InputObject $result -NotePropertyName 'Detail' -NotePropertyValue $Detail -Force
    $result
}

function Get-TwinStageDetail {
    # The sentence of a Pass: what was built, with the notes (a recorded topology, no avm flavor, no guardrails) and the drift state.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $drift = 'not run'
    foreach ($link in $Run.Link) { if (Test-TwinStageEqual -Left $link.Id -Right 'drift-engine') { $drift = Get-TwinStageResultText -Link $link } }
    $text = "Built the twin '$($Run.Twin.ResourceGroup)' as the stack '$($Run.Twin.StackName)' (region: $($Run.Twin.Region), group mode: $($Run.Twin.GroupMode), flavor: $($Run.Flavor), guardrails: $($Run.Guardrail), isolation proven in the plan and in the deployed group, drift: $drift)"
    if ($Run.Note.Count -gt 0) { $text = "$text; $($Run.Note -join '; ')" }
    "$text."
}

function Invoke-TwinStageV2 {
    <#
    .SYNOPSIS
        Runs the chain of Stage 1 v2 and returns the stage result; see the description of the module.

    .PARAMETER Parameters
        SubscriptionId, Region, SourceCellRg, TwinRg, RunId and TtlMinutes of the call: the region is the region of the run and never a constant of this module.

    .PARAMETER StageProfilePath
        The profile document (a JSON manifest or a bare module map); also the manifest of the run. Empty: an empty manifest.

    .PARAMETER ModuleRoot
        The folder of the module scripts. The default is the stage-modules/deploy folder of the repository; any other folder makes the evidence label mock.

    .PARAMETER CatalogRoot
        The catalog root of Resolve-StageProfile. Empty: the catalog of the repository.

    .PARAMETER RepoRoot
        The repository root where the stack template is read from. Empty: the root of this module.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][hashtable]$Parameters,
        [string]$StageProfilePath = '',
        [string]$CellType = 'validation-twin',
        [string]$ArtifactsDir = '',
        [string]$TopologyPath = '',
        [string]$ModuleRoot = $script:ShippedModuleRoot,
        [string]$CatalogRoot = '',
        [string]$RepoRoot = ''
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $whatIf = [bool]$WhatIfPreference
    $run = $null
    try {
        # The result of an earlier attempt goes first, so that a refusal or a failure leaves no stale file for Stage 2 to read (a stage 1 that only asks what would happen leaves the folder as it was).
        if (-not $whatIf) {
            $stale = [System.IO.Path]::Combine((Resolve-TwinStageArtifactsDir -ArtifactsDir $ArtifactsDir), $script:ResultFile)
            if ([System.IO.File]::Exists($stale)) { [System.IO.File]::Delete($stale) }
        }
        $option = @{ Parameter = $Parameters; StageProfilePath = $StageProfilePath; CellType = $CellType; ArtifactsDir = $ArtifactsDir; TopologyPath = $TopologyPath; WhatIf = $whatIf; ModuleRoot = $ModuleRoot; CatalogRoot = $CatalogRoot; RepoRoot = $RepoRoot }
        $run = New-TwinStageRun -Option $option
        Use-TwinStageTopology -Run $run
        Invoke-TwinStageFlavor -Run $run
        Assert-TwinStageLink -Link (Invoke-TwinStageLink -Run $run -Id 'twin-builder')
        Test-TwinStageRegion -Run $run
        $planned = Invoke-TwinStageIsolation -Run $run -Phase 'plan'
        if (-not $planned.Proven) {
            $why = $(if ($planned.Finding.Count -gt 0) { "findings: $($planned.Finding -join ', ')" } else { Get-TwinStageResultText -Link $planned.Link })
            throw (Get-TwinStageStop -Reason 'isolation-failed' -Detail 'plan' -Message "The isolation check of the twin plan failed ($why), so nothing is deployed.")
        }
        Invoke-TwinStageGuardrail -Run $run
        if ($whatIf -or -not $PSCmdlet.ShouldProcess($run.Plan.GroupName, 'deploy the twin stack')) {
            $run.WhatIf = $true
            $null = Invoke-TwinStageWhatIf -Run $run
            return (Complete-TwinStage -Run $run -Succeeded $true -Details "What-if only - az deployment sub what-if of the stack template for '$($run.Plan.GroupName)' ran (region: $($run.Parameter.Region), group mode: $($run.Plan.GroupMode), flavor: $($run.Flavor), guardrails: $($run.Guardrail)); nothing was deployed.")
        }
        Invoke-TwinStageExtra -Run $run
        Invoke-TwinStageDeploy -Run $run
        Complete-TwinStage -Run $run -Succeeded $true -Details (Get-TwinStageDetail -Run $run)
    }
    catch {
        $failure = $_.Exception
        $reason = 'engine-error'
        $detail = ''
        if ($failure -is [TwinStageStop]) { $reason = $failure.Reason; $detail = $failure.Detail }
        $text = $(if ($failure -is [TwinStageStop]) { $failure.Message } else { "Stage 1 v2 stopped on an unexpected error ($($failure.GetType().Name)): $($failure.Message)" })
        if ($null -eq $run) { return (New-TwinStageRefusal -Parameter $Parameters -Message $text -Reason $reason -Detail $detail -Stopwatch $stopwatch) }
        $outcome = Invoke-TwinStageUnwind -Run $run -Reason $reason -Detail $detail -Message $text
        Complete-TwinStage -Run $run -Succeeded $false -ErrorMessage $outcome.Message -Reason $outcome.Reason -Detail $outcome.Detail
    }
}

Export-ModuleMember -Function Test-TwinStackSelected, Invoke-TwinStageV2
