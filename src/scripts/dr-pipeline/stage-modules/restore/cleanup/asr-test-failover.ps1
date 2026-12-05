# Cleanup handler of the kind asr-test-failover. The file holds only functions. A pending test failover of a replicated
# item is proven by the run id of the ref and by the job name that the provider recorded as its proof (jobId): Test-AsrPendingJob compares the name with the job that the
# item names. The test failover is removed only through the Site Recovery cleanup action of the client (Start-AsrTestFailoverCleanup); the file holds no delete, no
# Site Recovery path of its own and no tag read, and the machine, its network interfaces and its disks go with the action of the platform.
#
# Everything the handler waits for shares ONE deadline, $AsrCleanupWaitSeconds after its start on the clock of AsrReplication (Get-AsrNow and Start-AsrSleep, read through
# the module so that one fake clock serves the handler and the waits of the client), and never Context.DeadlineUtc, which is the deadline of the drill: an expired
# deadline of the drill must not stop a cleanup. A wait that outlives it is the typed error Asr.CleanupNotFinished: the item stays pending and the ref stays in
# cleanupRefs, and Invoke-AsrOrphanReconcile and the drill-lifecycle group sweeper finish the cleanup later.

function Get-AsrTestFailoverNow {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
    & (Get-Module -Name AsrReplication) { Get-AsrNow }
}

function Wait-AsrTestFailoverPause {
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][double]$Seconds)

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
    & (Get-Module -Name AsrReplication) { param($Wait) Start-AsrSleep -Seconds $Wait } $Seconds
}

function Get-AsrTestFailoverLabel {
    # The item by its place among the cleanup refs of the kind (a name of a machine never reaches an error), or the item.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)

    $restore = $Context.PSObject.Properties['Restore']
    $list = $(if ($null -ne $restore -and $null -ne $restore.Value -and $null -ne $restore.Value.PSObject.Properties['CleanupRefs']) { @($restore.Value.CleanupRefs) } else { @() })
    $same = @($list | Where-Object { $null -ne $_ -and [string]::Equals([string]$_.kind, [string]$Ref.kind, [System.StringComparison]::Ordinal) })
    for ($index = 0; $index -lt $same.Count; $index++) {
        if ([string]::Equals([string]$same[$index].resourceId, [string]$Ref.resourceId, [System.StringComparison]::OrdinalIgnoreCase)) { return ('item {0}' -f ($index + 1)) }
    }
    'item'
}

function Build-AsrTestFailoverNotFinished {
    # Asr.CleanupNotFinished: the item by its place, the cleanup job when one was confirmed, and the seconds waited on the clock of the handler. No machine name.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Label, [AllowEmptyString()][string]$JobName, [Parameter(Mandatory)][datetime]$Started)

    $seconds = [int][math]::Max(0, [math]::Floor(((Get-AsrTestFailoverNow) - $Started).TotalSeconds))
    $arguments = @{ ErrorId = 'Asr.CleanupNotFinished'; SecondsWaited = $seconds; Items = [string[]]@($Label) }
    if (-not [string]::IsNullOrEmpty($JobName)) { $arguments['JobName'] = $JobName }
    New-AsrError @arguments
}

function Get-AsrTestFailoverProof {
    # The proof of one ref, from a fresh read of its item: {exists, proven, reason, item, jobId}. It never throws and reads no tag. Nothing pending is exists false; a pending test
    # failover is proven only when the ref belongs to this run, carries the name of a job and that name is the job that the item names.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
    $answer = [pscustomobject]@{ exists = $true; proven = $false; reason = 'read-failed'; item = $null; jobId = '' }
    $summary = $null
    try {
        $itemId = [string]$Ref.resourceId
        $summary = ConvertTo-AsrItemSummary -Item (Get-AsrReplicatedItem -Context $Context -VaultId (Get-AsrVaultIdOfItem -ItemId $itemId) -ItemId $itemId)
    }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'Asr.NotFound', [System.StringComparison]::Ordinal)) { $answer.exists = $false; $answer.reason = 'no-pending-test-failover' }
        return $answer
    }
    $answer.item = $summary
    $member = $Ref.PSObject.Properties['jobId']
    $jobId = $(if ($null -ne $member -and $member.Value -is [string]) { $member.Value } else { '' })
    $answer.jobId = $jobId
    $pending = Test-AsrPendingJob -Item $summary -JobId $jobId
    if (-not $pending.Pending) { $answer.exists = $false; $answer.reason = 'no-pending-test-failover'; return $answer }
    if (-not [string]::Equals([string]$Ref.createdByRunId, [string]$Context.RunId, [System.StringComparison]::Ordinal)) { $answer.reason = 'run-id-mismatch'; return $answer }
    if ($jobId.Length -eq 0) { $answer.reason = 'no-job-id'; return $answer }
    if (-not $pending.JobMatches) { $answer.reason = 'job-mismatch'; return $answer }
    $answer.proven = $true
    $answer.reason = $null
    $answer
}

function Test-AsrTestFailoverProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
    try { $proof = Get-AsrTestFailoverProof -Ref $Ref -Context $Context }
    catch { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'read-failed' } }
    [pscustomobject]@{ exists = $proof.exists; proven = $proof.proven; reason = $proof.reason }
}

function Remove-AsrTestFailoverResource {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
    $pollSeconds = 10
    $pauseSeconds = 10
    $pauseLimitSeconds = 60
    $proof = Get-AsrTestFailoverProof -Ref $Ref -Context $Context
    if (-not $proof.exists) { return [pscustomobject]@{ state = 'skipped'; reason = 'no-pending-test-failover' } }
    if (-not $proof.proven) { throw (New-AsrError -ErrorId 'Asr.ProvenanceUnproven') }
    if (-not $PSCmdlet.ShouldProcess('one pending test failover', 'Start its cleanup')) { return [pscustomobject]@{ state = 'skipped'; reason = 'what-if' } }

    $itemId = [string]$Ref.resourceId
    $vaultId = Get-AsrVaultIdOfItem -ItemId $itemId
    $label = Get-AsrTestFailoverLabel -Ref $Ref -Context $Context
    $started = Get-AsrTestFailoverNow
    $deadline = $started.AddSeconds($AsrCleanupWaitSeconds)
    $copy = [ordered]@{}
    foreach ($property in $Context.PSObject.Properties) { $copy[$property.Name] = $property.Value }
    $copy['DeadlineUtc'] = $deadline
    $bounded = [pscustomobject]$copy
    $minutesLeft = { [math]::Max(0.001, (($deadline - (Get-AsrTestFailoverNow)).TotalMinutes)) }

    # A job that is still in flight is waited for, within the one deadline; a job that failed or that the service no longer shows leaves the cleanup to be tried.
    try { $null = Wait-AsrJob -Context $bounded -JobId $proof.jobId -VaultId $vaultId -TimeoutMinutes (& $minutesLeft) -PollSeconds $pollSeconds -DeadlineUtc $deadline }
    catch {
        $id = $_.FullyQualifiedErrorId
        if ([string]::Equals($id, 'Asr.JobTimeout', [System.StringComparison]::Ordinal)) { throw (Build-AsrTestFailoverNotFinished -Label $label -JobName '' -Started $started) }
        if (-not [string]::Equals($id, 'Asr.JobFailed', [System.StringComparison]::Ordinal) -and -not [string]::Equals($id, 'Asr.NotFound', [System.StringComparison]::Ordinal)) { throw }
    }

    # The cleanup action; a 409 while a job runs is retried with a back-off inside the same deadline.
    $cleanupJob = $null
    $attempt = 0
    while ($true) {
        try { $cleanupJob = Start-AsrTestFailoverCleanup -Context $bounded -ItemId $itemId -RunId ([string]$Context.RunId); break }
        catch {
            if (-not [string]::Equals($_.FullyQualifiedErrorId, 'Asr.Conflict', [System.StringComparison]::Ordinal)) { throw }
            $left = ($deadline - (Get-AsrTestFailoverNow)).TotalSeconds
            if ($left -le 0) { throw (Build-AsrTestFailoverNotFinished -Label $label -JobName '' -Started $started) }
            Wait-AsrTestFailoverPause -Seconds ([math]::Min([math]::Min($pauseSeconds * [math]::Pow(2, $attempt), $pauseLimitSeconds), $left))
            $attempt++
        }
    }
    if ([string]::IsNullOrEmpty([string]$cleanupJob) -or [string]::Equals([string]$cleanupJob, 'already-clean', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ state = 'skipped'; reason = 'no-pending-test-failover' } }

    try { $null = Wait-AsrJob -Context $bounded -JobId ([string]$cleanupJob) -VaultId $vaultId -TimeoutMinutes (& $minutesLeft) -PollSeconds $pollSeconds -DeadlineUtc $deadline -RequireSuccess }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'Asr.JobTimeout', [System.StringComparison]::Ordinal)) { throw (Build-AsrTestFailoverNotFinished -Label $label -JobName ([string]$cleanupJob) -Started $started) }
        throw
    }

    # The service accepted the cleanup and its job succeeded: the item must no longer wait for it.
    try { $after = ConvertTo-AsrItemSummary -Item (Get-AsrReplicatedItem -Context $bounded -VaultId $vaultId -ItemId $itemId) }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'Asr.NotFound', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ state = 'removed'; reason = 'cleaned' } }
        throw
    }
    $listed = @($after.AllowedOperations | Where-Object { [string]::Equals($_, 'TestFailoverCleanup', [System.StringComparison]::OrdinalIgnoreCase) })
    if ($listed.Count -gt 0) { throw (New-AsrError -ErrorId 'Asr.CleanupNotApplied') }
    [pscustomobject]@{ state = 'removed'; reason = 'cleaned' }
}
