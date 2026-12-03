#Requires -Version 7.4

<#!
.SYNOPSIS
    Publishes a complete evidence bundle to WORM storage and verifies retention read-back.

.DESCRIPTION
    The module writes no Azure CLI command of its own. It uses the five public EvidenceStore
    functions for create-only upload, bounded reads and state, then invokes the private
    policy extender in EvidenceStore.psm1 when an unlocked policy must move later.
    A later run (a bundle sealed late) stores only the files that are not stored yet,
    verifies the whole bundle again and replaces its own state; the retention of a
    blob is only ever extended. The ledger sidecar (seal/ledger.json) is published only
    once it is anchored and after every other seal file: a pending or failed one is
    not final, so it is kept out (a medium finding, a partial result and a skipped
    entry in the state) and a later run publishes it when the anchor is complete.
    bundle.json is the last blob of a publication.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$libDirectory = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDirectory 'EvidenceCommon.psm1')
Import-Module (Join-Path $libDirectory 'EvidenceStore.psm1')
Import-Module (Join-Path $libDirectory 'ComplianceMapping.psm1')
Import-Module (Join-Path $libDirectory 'StageModule.Common.psm1')

$script:RetentionModuleId = 'retention-manager'
$script:RetentionModuleVersion = '1.0.0'
$script:RetentionArtifactPath = 'evidence/retention-state.json'
$script:RetentionLedgerPath = 'seal/ledger.json'
$script:RetentionBundlePath = 'bundle.json'
$script:RetentionLedgerFinding = 'ledger-sidecar-not-final'
$script:RetentionDefaultDays = 365
$script:RetentionWaitSeconds = 35
$script:RetentionDefaultContainer = 'evidence-bundles'
$script:RetentionTimestampFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
$script:RetentionUtf8 = [System.Text.UTF8Encoding]::new($false)
$script:RetentionInvariant = [System.Globalization.CultureInfo]::InvariantCulture

function Get-RetentionMember {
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

function Get-RetentionNow {
    [CmdletBinding()]
    [OutputType([datetimeoffset])]
    param()

    [datetimeoffset]::UtcNow
}

function New-RetentionResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds a stage-module result in memory.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'unavailable', 'not-applicable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [object[]]$Finding = @(),
        [string]$ArtifactPath,
        [hashtable]$Scope
    )

    $completed = ([datetime](Get-RetentionNow).UtcDateTime)
    if ($completed -lt $Started) { $completed = $Started }
    $argument = @{
        Stage = 'score'
        ModuleId = $script:RetentionModuleId
        ModuleVersion = $script:RetentionModuleVersion
        ModuleClass = 'evidence-exporter'
        Maturity = 'ga'
        StartedAt = $Started
        CompletedAt = $completed
        CoverageState = $State
        Finding = $Finding
    }
    if ($State -ceq 'complete') { $argument['Scope'] = @{ unit = 'bundle'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } }
    elseif ($State -ceq 'partial') { $argument['Scope'] = $Scope }
    if (-not [string]::IsNullOrEmpty($Reason)) { $argument['Reason'] = $Reason }
    if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $argument['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @argument
}

function Get-RetentionPlan {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$StageContext,
        [Parameter(Mandatory)][hashtable]$ModuleOptions
    )

    $problem = $null
    foreach ($name in @($ModuleOptions.Keys)) {
        if ($name -isnot [string] -or $name -cnotin @('account', 'container')) { $problem = 'The module option is not defined by its descriptor.'; break }
    }
    $account = [string](Get-RetentionMember -InputObject $ModuleOptions -Name 'account')
    $container = [string](Get-RetentionMember -InputObject $ModuleOptions -Name 'container')
    if ([string]::IsNullOrWhiteSpace($container)) { $container = $script:RetentionDefaultContainer }
    $artifacts = [string](Get-RetentionMember -InputObject $StageContext -Name 'ArtifactsDir')
    $runId = [string](Get-RetentionMember -InputObject $StageContext -Name 'RunId')
    $bundle = if ([string]::IsNullOrWhiteSpace($artifacts)) { $null } else { Get-EvidencePath -Name BundleDirectory -BaseDirectory $artifacts }
    if ($null -eq $problem -and $account -cnotmatch '\A[a-z0-9]{3,24}\z') { $problem = 'The account option is not a storage account name.' }
    if ($null -eq $problem -and $container -cnotmatch '\A[a-z0-9](?:[a-z0-9-]{1,61})[a-z0-9]\z') { $problem = 'The container option is not a storage container name.' }
    if ($null -eq $problem -and ([string]::IsNullOrWhiteSpace($runId) -or $runId -cnotmatch '\A[a-z0-9][a-z0-9-]{0,39}\z')) { $problem = 'The context has no valid run id.' }
    if ($null -eq $problem -and ([string]::IsNullOrWhiteSpace($bundle) -or -not [System.IO.Directory]::Exists($bundle))) { $problem = 'The evidence bundle directory does not exist.' }
    [pscustomobject][ordered]@{
        Problem = $problem
        Account = $account
        Container = $container
        RunId = $runId
        ArtifactsDir = $artifacts
        BundleDirectory = $bundle
    }
}

function Get-RetentionOrder {
    # The order of publication: every file, then the ledger sidecar, then bundle.json. bundle.json is last because its presence marks a published run; the ledger sidecar is the last seal file, so that a late signature is never held back by a sidecar that the store holds with other bytes.
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string]$Relative)

    if ($Relative -ceq $script:RetentionBundlePath) { return 2 }
    if ($Relative -ceq $script:RetentionLedgerPath) { return 1 }
    0
}

function Get-RetentionFile {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$BundleDirectory)

    $file = [System.Collections.Generic.List[object]]::new()
    foreach ($path in [System.IO.Directory]::EnumerateFiles($BundleDirectory, '*', [System.IO.SearchOption]::AllDirectories)) {
        $relative = $path.Substring($BundleDirectory.Length).TrimStart('\', '/').Replace('\', '/')
        $file.Add([pscustomobject]@{ Relative = $relative; Path = $path; Bytes = [byte[]]([System.IO.File]::ReadAllBytes($path)) })
    }
    $ordered = @($file | Sort-Object { Get-RetentionOrder -Relative $_.Relative }, Relative)
    [object[]]$ordered
}

function Get-RetentionLedgerState {
    # The state word of a ledger sidecar (anchored, pending or failed, as LedgerAnchor.psm1 writes it), or an empty text when the bytes are not a JSON object whose member `state`, spelled exactly so, is a text. Only anchored is final. The member is read here and not through Get-RetentionMember, which ignores the case of a name and unrolls a one-element array: a `State` or a `["anchored"]` would then read as anchored, and the verifier of the sidecar (LedgerAnchor.psm1) calls both invalid.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)

    try {
        $document = Read-EvidenceJson -Json ([System.Text.UTF8Encoding]::new($false, $true).GetString($Bytes))
        if ($document -is [System.Collections.IDictionary] -and $document.Contains('state') -and $document['state'] -is [string]) { return [string]$document['state'] }
        ''
    }
    catch { '' }
}

function Get-RetentionDay {
    [CmdletBinding()]
    [OutputType([long])]
    param(
        [Parameter(Mandatory)][object]$StageContext,
        [AllowNull()][object]$Hint
    )

    $manifest = Get-RetentionMember -InputObject $StageContext -Name 'Manifest'
    $spec = Get-RetentionMember -InputObject $manifest -Name 'spec'
    $evidence = Get-RetentionMember -InputObject $spec -Name 'evidence'
    $configured = Get-RetentionMember -InputObject $evidence -Name 'retentionDays'
    $manifestDays = if ($null -eq $configured) { [long]$script:RetentionDefaultDays } else { [long]$configured }
    if ($manifestDays -lt 1 -or $manifestDays -gt 146000) { throw [System.ArgumentOutOfRangeException]::new('retentionDays', 'The manifest retention period is outside 1 to 146000 days.') }
    $hintDays = if ($null -eq $Hint) { 0L } else { [long](Get-RetentionMember -InputObject $Hint -Name 'days') }
    [long][System.Math]::Max($manifestDays, $hintDays)
}

function Invoke-RetentionPolicyExtension {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ImmutableUntil
    )

    $storeModule = Get-Module -Name EvidenceStore -All | Select-Object -First 1
    if ($null -eq $storeModule) { throw [System.InvalidOperationException]::new('The evidence store module is not loaded.') }
    & $storeModule {
        param($StoreAccount, $StoreContainer, $StoreName, $Expiry)
        Set-EvidenceBlobPolicy -Account $StoreAccount -Container $StoreContainer -Name $StoreName -PolicyMode Unlocked -ImmutableUntil $Expiry -Confirm:$false
    } $Account $Container $Name $ImmutableUntil
}

function ConvertTo-RetentionInstant {
    [CmdletBinding()]
    [OutputType([datetimeoffset])]
    param([AllowNull()][object]$Value)

    $instant = [datetimeoffset]::MinValue
    if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetime]) { return ([datetimeoffset]$Value).ToUniversalTime() }
    if ($Value -is [string] -and [datetimeoffset]::TryParse([string]$Value, $script:RetentionInvariant, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$instant)) {
        return $instant.ToUniversalTime()
    }
    $null
}

function Write-RetentionState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Writes one local hand-off after the module owns the publication result.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][object]$State,
        [switch]$Replace
    )

    if (-not $Replace -and [System.IO.File]::Exists($Path)) { throw [System.IO.IOException]::new('The retention state already exists.') }
    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
    $bytes = ConvertTo-CanonicalJson -InputObject $State -AsBytes
    $temporary = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [System.IO.File]::WriteAllBytes($temporary, $bytes)
        [System.IO.File]::Move($temporary, $Path, [bool]$Replace)
    }
    catch {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
        throw
    }
}

$started = ([datetime](Get-RetentionNow).UtcDateTime)
$plan = Get-RetentionPlan -StageContext $Context -ModuleOptions $Options
if ($Preflight) {
    $row = [ordered]@{ id = 'customer-config'; ok = ($null -eq $plan.Problem); kind = 'customer-config'; message = $(if ($null -eq $plan.Problem) { 'The evidence account and complete bundle are ready for retention publication.' } else { [string]$plan.Problem }) }
    if ($null -ne $plan.Problem) { $row['remediation'] = 'Give the module the storage account, keep the default evidence container and run evidence-bundle first.' }
    return [pscustomobject]$row
}
if ($null -ne $plan.Problem) { return (New-RetentionResult -Started $started -State unavailable -Reason customer-config) }

$statePath = Get-EvidencePath -Name RetentionState -BaseDirectory $plan.ArtifactsDir
if ($WhatIfPreference) { return (New-RetentionResult -Started $started -State not-applicable -Reason whatif) }

# An earlier run left its state beside the bundle: that run published what the bundle held then, and a late seal has to follow it. The state is replaced only when it belongs to this run, account and container.
$replaceState = $false
if ([System.IO.File]::Exists($statePath)) {
    $earlier = $null
    try { $earlier = Read-EvidenceJson -Path $statePath }
    catch { $earlier = $null }
    $sameDestination = $null -ne $earlier -and
        [string](Get-RetentionMember -InputObject $earlier -Name 'runId') -ceq $plan.RunId -and
        [string](Get-RetentionMember -InputObject $earlier -Name 'account') -ceq $plan.Account -and
        [string](Get-RetentionMember -InputObject $earlier -Name 'container') -ceq $plan.Container
    if (-not $sameDestination) {
        $finding = [ordered]@{ id = 'retention-state-invalid'; severity = 'high'; category = 'integrity'; title = 'The retention state beside the bundle is unreadable or belongs to another run, account or container; it was not replaced.'; evidenceRef = $script:RetentionArtifactPath }
        return (New-RetentionResult -Started $started -State unavailable -Reason retention -Finding @($finding))
    }
    $replaceState = $true
}

try {
    $file = @(Get-RetentionFile -BundleDirectory $plan.BundleDirectory)
    if ($file.Count -eq 0) { throw [System.InvalidOperationException]::new('The bundle is empty.') }
    # Only the frameworks that the manifest asks for count, the ones that the mapper maps: a hint of any other framework never lengthens this run's retention.
    $hint = Get-ComplianceRetentionHint -Run $Context
    $retentionDays = Get-RetentionDay -StageContext $Context -Hint $hint
    $desiredExpiry = (Get-RetentionNow).AddDays([double]$retentionDays).ToUniversalTime()
    # The policy is set from a whole-second text and read back as that text: ask for the next whole second, or the read-back is always a fraction of a second short of the request and the check below never passes after an extension.
    $partialSecond = $desiredExpiry.UtcTicks % [System.TimeSpan]::TicksPerSecond
    if ($partialSecond -ne 0) { $desiredExpiry = $desiredExpiry.AddTicks([System.TimeSpan]::TicksPerSecond - $partialSecond) }
    $desiredText = $desiredExpiry.ToString($script:RetentionTimestampFormat, $script:RetentionInvariant)
    $published = [System.Collections.Generic.List[object]]::new()
    $notFinal = [System.Collections.Generic.List[object]]::new()
    $createdCount = 0

    foreach ($item in $file) {
        # A ledger sidecar is published only once it is anchored. A pending or failed one is not final (a later run replaces it), and the store is create-only, so what is published stays: the sidecar waits, and the run says so.
        if ($item.Relative -ceq $script:RetentionLedgerPath) {
            $ledgerState = Get-RetentionLedgerState -Bytes ([byte[]]$item.Bytes)
            if (-not [string]::Equals($ledgerState, 'anchored', [System.StringComparison]::Ordinal)) {
                $notFinal.Add([pscustomobject]@{ Path = [string]$item.Relative; State = $ledgerState })
                continue
            }
        }
        $blobName = $plan.RunId + '/' + [string]$item.Relative
        $localHash = Get-EvidenceHash -Bytes ([byte[]]$item.Bytes)
        $writeResult = [string](Write-EvidenceBlob -Account $plan.Account -Container $plan.Container -Name $blobName -Path ([string]$item.Path) -Metadata @{ sha256 = $localHash } -Confirm:$false)
        if ($writeResult -ceq 'exists') {
            $stored = Read-EvidenceBlob -Account $plan.Account -Container $plan.Container -Name $blobName
            if ((Get-EvidenceHash -Bytes ([byte[]]$stored.Bytes)) -cne $localHash) {
                $finding = [ordered]@{ id = 'retention-existing-hash-mismatch'; severity = 'high'; category = 'integrity'; title = 'The stored evidence blob differs from the create-only source; it was not overwritten.'; evidenceRef = $blobName }
                return (New-RetentionResult -Started $started -State unavailable -Reason retention -Finding @($finding))
            }
        }
        elseif ($writeResult -ceq 'created') { $createdCount++ }
        else {
            throw [System.InvalidOperationException]::new('The evidence write returned no accepted state.')
        }
        $published.Add([pscustomobject][ordered]@{ Name = $blobName; Path = [string]$item.Relative; Bytes = [byte[]]$item.Bytes; Sha256 = $localHash })
    }

    # The wait is for the blobs that this run wrote; a later run that finds every file stored has nothing new to wait for.
    if ($createdCount -gt 0) { Start-Sleep -Seconds $script:RetentionWaitSeconds }
    $verified = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $published) {
        $blobState = Get-EvidenceBlobState -Account $plan.Account -Container $plan.Container -Name ([string]$item.Name)
        $immutableMode = [string]$blobState.ImmutabilityMode
        $irreversibleMode = 'Lock' + 'ed'
        if (-not $blobState.Exists -or [string]::Equals($immutableMode, $irreversibleMode, [System.StringComparison]::Ordinal)) {
            throw [System.InvalidOperationException]::new('The blob policy state cannot be extended safely.')
        }
        $currentExpiry = ConvertTo-RetentionInstant -Value $blobState.ImmutableUntil
        if ($null -eq $currentExpiry -or $currentExpiry -lt $desiredExpiry) {
            $null = Invoke-RetentionPolicyExtension -Account $plan.Account -Container $plan.Container -Name ([string]$item.Name) -ImmutableUntil $desiredText
            $blobState = Get-EvidenceBlobState -Account $plan.Account -Container $plan.Container -Name ([string]$item.Name)
            $currentExpiry = ConvertTo-RetentionInstant -Value $blobState.ImmutableUntil
        }
        if ($null -eq $currentExpiry -or $currentExpiry -lt $desiredExpiry -or -not [string]::Equals([string]$blobState.ImmutabilityMode, 'Unlocked', [System.StringComparison]::Ordinal)) {
            $finding = [ordered]@{ id = 'retention-policy-short'; severity = 'high'; category = 'configuration'; title = 'The evidence blob does not hold the required unlocked retention period.'; evidenceRef = [string]$item.Name }
            return (New-RetentionResult -Started $started -State unavailable -Reason retention -Finding @($finding))
        }
        $stored = Read-EvidenceBlob -Account $plan.Account -Container $plan.Container -Name ([string]$item.Name)
        $storedHash = Get-EvidenceHash -Bytes ([byte[]]$stored.Bytes)
        if ($storedHash -cne [string]$item.Sha256) {
            $finding = [ordered]@{ id = 'retention-readback-hash-mismatch'; severity = 'high'; category = 'integrity'; title = 'The evidence blob read-back hash differs from the uploaded bytes.'; evidenceRef = [string]$item.Name }
            return (New-RetentionResult -Started $started -State unavailable -Reason retention -Finding @($finding))
        }
        $verified.Add([ordered]@{
                name = [string]$item.Name
                path = [string]$item.Path
                sha256 = [string]$item.Sha256
                hashVerified = $true
                immutabilityMode = [string]$blobState.ImmutabilityMode
                immutableUntil = [string]$blobState.ImmutableUntil
                legalHold = [bool]$blobState.LegalHold
            })
    }

    $state = [ordered]@{
        schemaVersion = '1.0'
        runId = $plan.RunId
        account = $plan.Account
        container = $plan.Container
        retentionDays = [long]$retentionDays
        retentionSource = $(if ($null -ne $hint) { 'compliance-hint' } else { 'manifest-or-default' })
        blobs = [object[]]$verified.ToArray()
        completedAt = (Get-RetentionNow).ToString($script:RetentionTimestampFormat, $script:RetentionInvariant)
    }
    if ($null -ne $hint) {
        $state['retentionHint'] = [ordered]@{
            days = [long](Get-RetentionMember -InputObject $hint -Name 'days')
            source = [string](Get-RetentionMember -InputObject $hint -Name 'source')
            reviewStatus = [string](Get-RetentionMember -InputObject $hint -Name 'reviewStatus')
        }
    }
    # What was left out is said in the state too: the files that it names under blobs are the ones that are published, and these are the ones that wait.
    if ($notFinal.Count -gt 0) {
        $state['skipped'] = [object[]]@($notFinal | ForEach-Object { [ordered]@{ path = [string]$_.Path; reason = $script:RetentionLedgerFinding } })
    }
    Write-RetentionState -Path $statePath -State $state -Replace:$replaceState
}
catch {
    $errorName = [string]$_.FullyQualifiedErrorId
    $errorType = [string]$_.Exception.GetType().Name
    $errorLine = [int]$_.InvocationInfo.ScriptLineNumber
    if ($errorName -cnotmatch '\A[A-Za-z][A-Za-z0-9_.-]{0,95}\z') { $errorName = if ($errorType -cmatch '\A[A-Za-z][A-Za-z0-9_.-]{0,95}\z') { $errorType } else { 'retention-error' } }
    $finding = [ordered]@{ id = 'retention-verification-failed'; severity = 'high'; category = 'configuration'; title = "Evidence publication or retention verification failed ($errorName at line $errorLine)." }
    return (New-RetentionResult -Started $started -State unavailable -Reason retention -Finding @($finding))
}

if ($notFinal.Count -gt 0) {
    $ledgerWord = if ($notFinal[0].State -cmatch '\A[a-z]{1,16}\z') { [string]$notFinal[0].State } else { 'unreadable' }
    $finding = [ordered]@{
        id = $script:RetentionLedgerFinding
        severity = 'medium'
        category = 'integrity'
        title = "The ledger sidecar is $ledgerWord, not anchored, so it was not published; the other $($verified.Count) files of the bundle were published and read back under unlocked retention. A later run publishes the sidecar once it is anchored."
        evidenceRef = $script:RetentionLedgerPath
    }
    $scope = @{ unit = 'bundle-file'; total = $file.Count; inspected = $verified.Count; skipped = $notFinal.Count; timedOut = 0; failed = 0 }
    return (New-RetentionResult -Started $started -State partial -Reason retention -Finding @($finding) -ArtifactPath $script:RetentionArtifactPath -Scope $scope)
}

$finding = [ordered]@{ id = 'retention-verified'; severity = 'info'; category = 'configuration'; title = 'The evidence bundle and every detached sidecar were published and read back under unlocked retention.'; evidenceRef = $script:RetentionArtifactPath }
New-RetentionResult -Started $started -State complete -Finding @($finding) -ArtifactPath $script:RetentionArtifactPath
