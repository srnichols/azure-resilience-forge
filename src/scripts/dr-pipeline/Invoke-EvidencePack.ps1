#Requires -Version 7.4

<#!
.SYNOPSIS
    Runs the evidence-pack chain after a drill.

.DESCRIPTION
    Invoke-EvidencePack resolves one score-stage row at a time and runs the modules in
    the order of the evidence modules, from evidence-export to retention-manager. It is intentionally
    explicit: the drill driver does not call it and no scheduled hook is added. Module advisory failures are recorded and later steps
    still run. A resume skips only an output that is already verifiable.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', '', Justification = '-Profile is part of the parameter signature that a test pins, and the stage runner accepts it as a manifest path.')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ArtifactsDir,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$RunId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Manifest,
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Region,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SourceCellRg,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TwinRg,
    [ValidateNotNullOrEmpty()][string]$Profile,
    [ValidateSet('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics', IgnoreCase = $false)]
    [string]$CellType = 'validation-twin',
    [string]$WorkspaceResourceId,
    [switch]$Resume
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$libraryDirectory = Join-Path $PSScriptRoot 'lib'
Import-Module (Join-Path $libraryDirectory 'EvidenceCommon.psm1')
Import-Module (Join-Path $libraryDirectory 'StageModule.Common.psm1')
Import-Module (Join-Path $libraryDirectory 'StageProfile.psm1')
Import-Module (Join-Path $libraryDirectory 'StageOrchestrator.psm1')
Import-Module (Join-Path $libraryDirectory 'MeasuredRecovery.psm1')
Import-Module (Join-Path $libraryDirectory 'ScoreV2.psm1')
Import-Module (Join-Path $libraryDirectory 'EvidenceBundle.psm1')

$script:EvidencePackOrder = [string[]]@(
    'evidence-export'
    'compliance-mapper'
    'oscal-exporter'
    'cloudevents-emitter'
    'otel-spans'
    'auditor-report'
    'evidence-bundle'
    'report-signer'
    'ledger-anchor'
    'retention-manager'
)
$script:EvidencePackOptional = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@('oscal-exporter', 'cloudevents-emitter', 'otel-spans'),
    [System.StringComparer]::Ordinal
)
$script:EvidencePackCore = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@($script:EvidencePackOrder | Where-Object { -not $script:EvidencePackOptional.Contains($_) }),
    [System.StringComparer]::Ordinal
)
$script:EvidencePackUtf8 = [System.Text.UTF8Encoding]::new($false)

function Get-EvidencePackMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in @($InputObject.Keys)) {
            if ([string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $InputObject[$key] }
        }
        return $null
    }
    $property = @($InputObject.PSObject.Properties | Where-Object { [string]::Equals($_.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
    if ($property.Count -eq 0) { return $null }
    $property[0].Value
}

function ConvertTo-EvidencePackOption {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([AllowNull()][object]$Value)

    $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in @($Value.Keys)) { $map[[string]$key] = $Value[$key] }
    }
    elseif ($null -ne $Value -and $Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $Value.PSObject.Properties) { $map[$property.Name] = $property.Value }
    }
    $map
}

function ConvertTo-EvidencePackRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Row,
        [Parameter(Mandatory)][bool]$Enabled
    )

    $map = [ordered]@{}
    if ($Row -is [System.Collections.IDictionary]) {
        foreach ($key in @($Row.Keys)) { $map[[string]$key] = $Row[$key] }
    }
    else {
        foreach ($property in $Row.PSObject.Properties) { $map[$property.Name] = $property.Value }
    }
    $map['enabled'] = $Enabled
    $map['options'] = (ConvertTo-EvidencePackOption -Value $map['options'])
    [pscustomobject]$map
}

function Get-EvidencePackStepResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][bool]$Skipped,
        [AllowNull()][object]$Result,
        [AllowNull()][object]$Run
    )

    $state = if ($Skipped) { 'skipped-resume' } elseif ($null -eq $Result) { 'unavailable' } else { [string](Get-EvidencePackMember -InputObject (Get-EvidencePackMember -InputObject $Result -Name 'coverage') -Name 'state') }
    $reason = if ($Skipped) { 'verified-output' } elseif ($null -eq $Result) { 'engine-error' } else { [string](Get-EvidencePackMember -InputObject (Get-EvidencePackMember -InputObject $Result -Name 'coverage') -Name 'reason') }
    [pscustomobject][ordered]@{ id = $Id; state = $state; reason = $reason; result = $Result; run = $Run }
}

function Write-EvidencePackFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Writes a local evidence hand-off only after the runner owns the approved operation.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes
    )

    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
    $temporary = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [System.IO.File]::WriteAllBytes($temporary, $Bytes)
        [System.IO.File]::Move($temporary, $Path, $true)
    }
    catch {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
        throw
    }
}

function Write-EvidencePackStageRecord {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Writes the local stage record that Get-EvidenceRun reads for the next pack step.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ArtifactsRoot,
        [Parameter(Mandatory)][string]$PackRunId,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Result
    )

    $record = [ordered]@{
        schemaVersion = '1.0'
        runId = $PackRunId
        stage = 'score'
        moduleResults = [object[]]$Result
    }
    $path = Join-Path $ArtifactsRoot 'stage-evidence-result.json'
    Write-EvidencePackFile -Path $path -Bytes (ConvertTo-CanonicalJson -InputObject $record -AsBytes)
}

function Get-EvidencePackStage1Result {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ArtifactsRoot)

    $path = Join-Path $ArtifactsRoot 'stage-1-result.json'
    if (-not [System.IO.File]::Exists($path)) { return $null }
    Read-EvidenceJson -Path $path
}

function Write-EvidencePackMeasurementFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates the two missing recovery-score hand-off files for the bundle and never overwrites existing evidence.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ArtifactsRoot,
        [Parameter(Mandatory)][pscustomobject]$StageContext,
        [Parameter(Mandatory)][pscustomobject]$ManifestDocument
    )

    $measuredPath = Join-Path $ArtifactsRoot 'measured-recovery.json'
    $scorePath = Join-Path $ArtifactsRoot 'score-v2-result.json'
    # Both files exist after the first call, and neither is ever overwritten: a resume has nothing to create, and so no reason to read the whole run, whose export state may be the file that a resume is about to replace.
    if ([System.IO.File]::Exists($measuredPath) -and [System.IO.File]::Exists($scorePath)) { return }
    $run = Get-EvidenceRun -ArtifactsDir $ArtifactsRoot -Context $StageContext -ManifestPath $Manifest
    $targets = Get-RecoveryTargets -Manifest $ManifestDocument
    $measured = Get-MeasuredRecovery -Results @($run['Results']) -Targets $targets
    $score = Get-ScoreV2 -StageResults @($run['Results']) -Measurements $measured -Targets $targets
    if (-not [System.IO.File]::Exists($measuredPath)) {
        Write-EvidencePackFile -Path $measuredPath -Bytes (ConvertTo-CanonicalJson -InputObject $measured -AsBytes)
    }
    if (-not [System.IO.File]::Exists($scorePath)) {
        Write-EvidencePackFile -Path $scorePath -Bytes (ConvertTo-CanonicalJson -InputObject $score -AsBytes)
    }
    [pscustomobject]@{ Measured = $measured; Score = $score }
}

function Test-EvidencePackExistingOutput {
    <#
    .SYNOPSIS
        Whether the output of a step can be verified as it stands, so that a resume may skip the step.

    .DESCRIPTION
        An output that cannot be read, or that is not shaped as its step writes it, cannot be verified: the answer is false, the step runs again and says what is wrong. The publication state counts only when it names this
        run, this account and this container, as retention-manager itself requires before it replaces a state, and every file of the bundle with its current hash.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$ArtifactsRoot,
        [Parameter(Mandatory)][string]$PackRunId,
        [Parameter(Mandatory)][AllowEmptyString()][string]$RetentionAccount,
        [Parameter(Mandatory)][string]$RetentionContainer
    )

    $moduleResultPath = Join-Path $ArtifactsRoot 'stage-modules' 'score' ($Id + '.json')
    if (-not [System.IO.File]::Exists($moduleResultPath)) { return $false }
    try { $moduleResult = Read-EvidenceJson -Path $moduleResultPath }
    catch { return $false }
    $state = [string](Get-EvidencePackMember -InputObject (Get-EvidencePackMember -InputObject $moduleResult -Name 'coverage') -Name 'state')
    if ($state -cne 'complete') { return $false }

    $work = Get-EvidencePath -Name WorkDirectory -BaseDirectory $ArtifactsRoot
    $bundle = Get-EvidencePath -Name BundleDirectory -BaseDirectory $ArtifactsRoot
    try {
        switch ($Id) {
            'evidence-export' {
                $path = Get-EvidencePath -Name ExportState -BaseDirectory $work
                if (-not [System.IO.File]::Exists($path)) { return $false }
                return ([string](Read-EvidenceJson -Path $path)['state'] -ceq 'verified')
            }
            'compliance-mapper' { return [System.IO.File]::Exists((Get-EvidencePath -Name ComplianceMapping -BaseDirectory $work)) }
            'oscal-exporter' { return [System.IO.File]::Exists((Join-Path $work 'oscal' 'assessment-results.json')) }
            'cloudevents-emitter' { return [System.IO.File]::Exists((Get-EvidencePath -Name CloudEventsFile -BaseDirectory $work)) }
            'otel-spans' { return [System.IO.File]::Exists((Get-EvidencePath -Name OtelSpans -BaseDirectory $work)) }
            'auditor-report' { return [System.IO.File]::Exists((Get-EvidencePath -Name ReportFile -BaseDirectory $work)) }
            'evidence-bundle' {
                if (-not [System.IO.Directory]::Exists($bundle)) { return $false }
                return [bool](Test-EvidenceBundle -Path $bundle).Valid
            }
            'report-signer' {
                if (-not [System.IO.Directory]::Exists($bundle)) { return $false }
                $check = Test-EvidenceBundle -Path $bundle -RequireSigned
                return $check.Signature.State -in @('valid', 'valid-unpinned') -and $check.Valid
            }
            'ledger-anchor' {
                if (-not [System.IO.Directory]::Exists($bundle)) { return $false }
                $check = Test-EvidenceBundle -Path $bundle -RequireAnchored
                return $check.Anchor.State -in @('valid', 'valid-unpinned') -and $check.Valid
            }
            'retention-manager' {
                $path = Get-EvidencePath -Name RetentionState -BaseDirectory $ArtifactsRoot
                if (-not [System.IO.File]::Exists($path) -or -not [System.IO.Directory]::Exists($bundle)) { return $false }
                $state = Read-EvidenceJson -Path $path
                # A state that was written for another run, account or container is no publication here, whatever its hashes say: the step runs, and the module refuses to replace that state.
                if ([string](Get-EvidencePackMember -InputObject $state -Name 'runId') -cne $PackRunId -or
                    [string](Get-EvidencePackMember -InputObject $state -Name 'account') -cne $RetentionAccount -or
                    [string](Get-EvidencePackMember -InputObject $state -Name 'container') -cne $RetentionContainer) { return $false }
                $stored = @($state['blobs'])
                if ($stored.Count -eq 0 -or @($stored | Where-Object { -not [bool]$_['hashVerified'] }).Count -gt 0) { return $false }
                # A seal added after the publication (a late signature) is a file that the state does not name yet: the step has to run again for it.
                $publishedHash = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
                foreach ($blob in $stored) { $publishedHash[[string]$blob['path']] = [string]$blob['sha256'] }
                foreach ($file in [System.IO.Directory]::EnumerateFiles($bundle, '*', [System.IO.SearchOption]::AllDirectories)) {
                    $relative = $file.Substring($bundle.Length).TrimStart('\', '/').Replace('\', '/')
                    if (-not $publishedHash.ContainsKey($relative) -or $publishedHash[$relative] -cne (Get-EvidenceHash -Path $file)) { return $false }
                }
                return $true
            }
            default { return $false }
        }
    }
    catch { return $false }
}

function New-EvidencePackUnavailableResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds a result for an advisory module failure.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Id)

    New-StageModuleResult -Stage score -ModuleId $Id -ModuleClass evidence-exporter -Maturity ga -CoverageState unavailable -Reason engine-error -Finding @(
        [ordered]@{ id = ($Id + '-orchestration-refused'); severity = 'info'; category = 'configuration'; title = 'The evidence-pack runner could not execute this advisory step.' }
    )
}

$artifactsRoot = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ArtifactsDir)
if (-not [System.IO.Directory]::Exists($artifactsRoot)) { throw [System.IO.DirectoryNotFoundException]::new('The artifacts directory does not exist.') }
if (-not [System.IO.File]::Exists($Manifest)) { throw [System.IO.FileNotFoundException]::new('The manifest file does not exist.') }

$manifestDocument = ConvertTo-StageManifest -Path $Manifest
$profileArgument = @{ Manifest = $manifestDocument; CellType = $CellType; Stage = 'score' }
if ($PSBoundParameters.ContainsKey('Profile')) { $profileArgument['ProfilePath'] = $Profile }
$rows = @(Resolve-StageProfile @profileArgument)
$rowById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
foreach ($row in $rows) { $rowById[[string](Get-EvidencePackMember -InputObject $row -Name 'id')] = $row }
foreach ($id in $script:EvidencePackOrder) {
    if (-not $rowById.ContainsKey($id)) { throw [System.InvalidOperationException]::new("The score profile has no '$id' row.") }
}

$exportOptions = ConvertTo-EvidencePackOption -Value (Get-EvidencePackMember -InputObject $rowById['evidence-export'] -Name 'options')
$retentionOptions = ConvertTo-EvidencePackOption -Value (Get-EvidencePackMember -InputObject $rowById['retention-manager'] -Name 'options')
if ($exportOptions.Contains('account') -and -not [string]::IsNullOrWhiteSpace([string]$exportOptions['account'])) {
    $retentionOptions['account'] = [string]$exportOptions['account']
}
if (-not $retentionOptions.Contains('container') -or [string]::IsNullOrWhiteSpace([string]$retentionOptions['container'])) {
    $retentionOptions['container'] = 'evidence-bundles'
}
# The destination of the publication as retention-manager will read it: a resume compares the state that an earlier run left with this.
$retentionAccount = [string]$retentionOptions['account']
$retentionContainer = [string]$retentionOptions['container']

$stage1 = Get-EvidencePackStage1Result -ArtifactsRoot $artifactsRoot
$contextArgument = @{
    Stage = 'score'
    RunId = $RunId
    SubscriptionId = $SubscriptionId
    Region = $Region
    SourceCellRg = $SourceCellRg
    TwinRg = $TwinRg
    CellType = $CellType
    ArtifactsDir = $artifactsRoot
    Manifest = $manifestDocument
    Stage1Result = $stage1
    WorkspaceResourceId = $(if ([string]::IsNullOrWhiteSpace($WorkspaceResourceId)) { '' } else { $WorkspaceResourceId })
    DeadlineUtc = [datetime]::UtcNow.AddHours(2)
}
$context = New-StageContext @contextArgument
if (-not $PSCmdlet.ShouldProcess($RunId, 'Run the explicit evidence pack')) {
    return [pscustomobject][ordered]@{ runId = $RunId; state = 'not-applicable'; steps = [object[]]@(); bundleSha256 = $null }
}

$null = Write-EvidencePackMeasurementFile -ArtifactsRoot $artifactsRoot -StageContext $context -ManifestDocument $manifestDocument
$moduleRoot = Join-Path $PSScriptRoot 'stage-modules' 'score'
$resultById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
$step = [System.Collections.Generic.List[object]]::new()
foreach ($id in $script:EvidencePackOrder) {
    $row = $rowById[$id]
    $resolvedEnabled = [bool](Get-EvidencePackMember -InputObject $row -Name 'enabled')
    $enabled = if ($script:EvidencePackOptional.Contains($id)) { $resolvedEnabled } else { $true }
    $packRow = ConvertTo-EvidencePackRow -Row $row -Enabled $enabled
    if ($id -ceq 'retention-manager') { $packRow.options = $retentionOptions }
    if (-not $enabled) {
        $step.Add((Get-EvidencePackStepResult -Id $id -Skipped $false -Result $null -Run $null))
        continue
    }

    $run = $null
    $skip = $false
    if ($Resume -and (Test-EvidencePackExistingOutput -Id $id -ArtifactsRoot $artifactsRoot -PackRunId $RunId -RetentionAccount $retentionAccount -RetentionContainer $retentionContainer)) {
        $skip = $true
        $resultPath = Join-Path $artifactsRoot 'stage-modules' 'score' ($id + '.json')
        $result = Read-EvidenceJson -Path $resultPath
    }
    else {
        try {
            $run = Invoke-StageModules -Stage score -ModuleRoot $moduleRoot -Profile ([object[]]@($packRow)) -Context $context
            $result = @($run.results | Where-Object { [string](Get-EvidencePackMember -InputObject (Get-EvidencePackMember -InputObject $_ -Name 'module') -Name 'id') -ceq $id } | Select-Object -First 1)
            if ($result.Count -eq 0) { $result = New-EvidencePackUnavailableResult -Id $id }
            else { $result = $result[0] }
        }
        catch { $result = New-EvidencePackUnavailableResult -Id $id }
    }
    $resultById[$id] = $result
    $step.Add((Get-EvidencePackStepResult -Id $id -Skipped $skip -Result $result -Run $run))
    $record = [object[]]@($resultById.Values)
    [array]::Sort($record, [System.Comparison[object]] {
            param($left, $right)
            $leftId = [string](Get-EvidencePackMember -InputObject (Get-EvidencePackMember -InputObject $left -Name 'module') -Name 'id')
            $rightId = [string](Get-EvidencePackMember -InputObject (Get-EvidencePackMember -InputObject $right -Name 'module') -Name 'id')
            $leftIndex = [array]::IndexOf($script:EvidencePackOrder, $leftId)
            $rightIndex = [array]::IndexOf($script:EvidencePackOrder, $rightId)
            $leftIndex.CompareTo($rightIndex)
        })
    Write-EvidencePackStageRecord -ArtifactsRoot $artifactsRoot -PackRunId $RunId -Result $record
}

$bundleDirectory = Get-EvidencePath -Name BundleDirectory -BaseDirectory $artifactsRoot
$bundlePath = Get-EvidencePath -Name BundleFile -BaseDirectory $bundleDirectory
$bundleHash = if ([System.IO.File]::Exists($bundlePath)) { Get-EvidenceHash -Path $bundlePath } else { $null }
$overall = if (@($step | Where-Object { $_.state -cne 'complete' -and $_.state -cne 'skipped-resume' }).Count -eq 0) { 'complete' } else { 'partial' }
[pscustomobject][ordered]@{
    runId = $RunId
    state = $overall
    steps = [object[]]$step.ToArray()
    bundlePath = $(if ([System.IO.File]::Exists($bundlePath)) { $bundlePath } else { $null })
    bundleSha256 = $bundleHash
}
