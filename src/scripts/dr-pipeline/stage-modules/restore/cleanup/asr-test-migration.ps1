# Cleanup handler of the kind asr-test-migration. The file holds only functions. A pending test migration of a migration item is proven by
# the run id of the ref and by the job name that the provider recorded as its proof (jobId): Test-AsrPendingJob -Kind migration compares the name with the job that the item names.
# The test migration is removed only through the Azure Migrate cleanup action of the client (Start-AsrTestMigrateCleanup); the file holds no delete, no complete-migration and no migrate
# call, no Site Recovery path of its own and no tag read, and the machine goes with the action of the platform.
#
# Everything the handler waits for shares ONE deadline, $AsrCleanupWaitSeconds after its start on the clock of AsrReplication (Get-AsrNow and Start-AsrSleep, read through the module so
# that one fake clock serves the handler and the waits of the client), and never Context.DeadlineUtc, which is the deadline of the drill: an expired deadline of the drill must not stop a
# cleanup. A wait that outlives it is the typed error Asr.CleanupNotFinished: the item stays pending and the ref stays in cleanupRefs for Invoke-AsrOrphanReconcile.
#
# unverified: a migration item that has no test migration pending lists TestMigrateCleanup all the same (the quoted sample does), so no function here reads "the operation is no longer
# listed" as "cleaned": the proof is the current job of the item, which a migration item names with a job id only while a job runs.

function Get-AsrTestMigrationNow {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
    & (Get-Module -Name AsrReplication) { Get-AsrNow }
}

function Wait-AsrTestMigrationPause {
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][double]$Seconds)

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
    & (Get-Module -Name AsrReplication) { param($Wait) Start-AsrSleep -Seconds $Wait } $Seconds
}

function Get-AsrTestMigrationLabel {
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

function Build-AsrTestMigrationNotFinished {
    # Asr.CleanupNotFinished: the item by its place, the cleanup job when one was confirmed, and the seconds waited on the clock of the handler. No machine name.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Label, [AllowEmptyString()][string]$JobName, [Parameter(Mandatory)][datetime]$Started)

    $seconds = [int][math]::Max(0, [math]::Floor(((Get-AsrTestMigrationNow) - $Started).TotalSeconds))
    $arguments = @{ ErrorId = 'Asr.CleanupNotFinished'; SecondsWaited = $seconds; Items = [string[]]@($Label) }
    if (-not [string]::IsNullOrEmpty($JobName)) { $arguments['JobName'] = $JobName }
    New-AsrError @arguments
}

function ConvertTo-AsrTestMigrationPendingItem {
    # Test-AsrPendingJob reads a summary through TestFailoverState, which a migration summary does not have, and so would read every migration item as nothing pending: it is given the
    # item in the form of the service instead (allowedOperations and a current job whose id is the job name that the summary holds; a bare name is read as a name).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Summary)

    [pscustomobject]@{
        properties = [pscustomobject]@{
            allowedOperations = @($Summary.AllowedOperations)
            testMigrateState  = [string]$Summary.TestMigrateState
            currentJob        = [pscustomobject]@{ jobName = [string]$Summary.CurrentScenarioName; jobId = [string]$Summary.CurrentJobName }
        }
    }
}

function Get-AsrTestMigrationProof {
    # The proof of one ref, from a fresh read of its item: {exists, proven, reason, item, jobId}. It never throws and reads no tag. Nothing pending is exists false; a pending test migration is
    # proven only when the ref belongs to this run, carries the name of a job and that name is the job that the item names.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
    $answer = [pscustomobject]@{ exists = $true; proven = $false; reason = 'read-failed'; item = $null; jobId = '' }
    $summary = $null
    try {
        $itemId = [string]$Ref.resourceId
        $summary = Get-AsrMigrationItem -Context $Context -VaultId (Get-AsrVaultIdOfItem -ItemId $itemId) -ItemId $itemId
    }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'Asr.NotFound', [System.StringComparison]::Ordinal)) { $answer.exists = $false; $answer.reason = 'no-pending-test-migration' }
        return $answer
    }
    $answer.item = $summary
    $member = $Ref.PSObject.Properties['jobId']
    $jobId = $(if ($null -ne $member -and $member.Value -is [string]) { $member.Value } else { '' })
    $answer.jobId = $jobId
    $pending = Test-AsrPendingJob -Item (ConvertTo-AsrTestMigrationPendingItem -Summary $summary) -JobId $jobId -Kind migration
    if (-not $pending.Pending) { $answer.exists = $false; $answer.reason = 'no-pending-test-migration'; return $answer }
    if (-not [string]::Equals([string]$Ref.createdByRunId, [string]$Context.RunId, [System.StringComparison]::Ordinal)) { $answer.reason = 'run-id-mismatch'; return $answer }
    if ($jobId.Length -eq 0) { $answer.reason = 'no-job-id'; return $answer }
    if (-not $pending.JobMatches) { $answer.reason = 'job-mismatch'; return $answer }
    $answer.proven = $true
    $answer.reason = $null
    $answer
}

function Test-AsrTestMigrationProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AsrReplication.psm1') -ErrorAction Stop
    try { $proof = Get-AsrTestMigrationProof -Ref $Ref -Context $Context }
    catch { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'read-failed' } }
    [pscustomobject]@{ exists = $proof.exists; proven = $proof.proven; reason = $proof.reason }
}

function Remove-AsrTestMigrationResource {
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
    $proof = Get-AsrTestMigrationProof -Ref $Ref -Context $Context
    if (-not $proof.exists) { return [pscustomobject]@{ state = 'skipped'; reason = 'no-pending-test-migration' } }
    if (-not $proof.proven) { throw (New-AsrError -ErrorId 'Asr.ProvenanceUnproven') }
    if (-not $PSCmdlet.ShouldProcess('one pending test migration', 'Start its cleanup')) { return [pscustomobject]@{ state = 'skipped'; reason = 'what-if' } }

    $itemId = [string]$Ref.resourceId
    $vaultId = Get-AsrVaultIdOfItem -ItemId $itemId
    $label = Get-AsrTestMigrationLabel -Ref $Ref -Context $Context
    $started = Get-AsrTestMigrationNow
    $deadline = $started.AddSeconds($AsrCleanupWaitSeconds)
    $copy = [ordered]@{}
    foreach ($property in $Context.PSObject.Properties) { $copy[$property.Name] = $property.Value }
    $copy['DeadlineUtc'] = $deadline
    $bounded = [pscustomobject]$copy
    $minutesLeft = { [math]::Max(0.001, (($deadline - (Get-AsrTestMigrationNow)).TotalMinutes)) }

    # A job that is still in flight is waited for, within the one deadline; a job that failed or that the service no longer shows leaves the cleanup to be tried.
    try { $null = Wait-AsrJob -Context $bounded -JobId $proof.jobId -VaultId $vaultId -TimeoutMinutes (& $minutesLeft) -PollSeconds $pollSeconds -DeadlineUtc $deadline }
    catch {
        $id = $_.FullyQualifiedErrorId
        if ([string]::Equals($id, 'Asr.JobTimeout', [System.StringComparison]::Ordinal)) { throw (Build-AsrTestMigrationNotFinished -Label $label -JobName '' -Started $started) }
        if (-not [string]::Equals($id, 'Asr.JobFailed', [System.StringComparison]::Ordinal) -and -not [string]::Equals($id, 'Asr.NotFound', [System.StringComparison]::Ordinal)) { throw }
    }

    # The cleanup action; a 409 while a job runs is retried with a back-off inside the same deadline.
    $cleanupJob = $null
    $attempt = 0
    while ($true) {
        try { $cleanupJob = Start-AsrTestMigrateCleanup -Context $bounded -ItemId $itemId -RunId ([string]$Context.RunId); break }
        catch {
            if (-not [string]::Equals($_.FullyQualifiedErrorId, 'Asr.Conflict', [System.StringComparison]::Ordinal)) { throw }
            $left = ($deadline - (Get-AsrTestMigrationNow)).TotalSeconds
            if ($left -le 0) { throw (Build-AsrTestMigrationNotFinished -Label $label -JobName '' -Started $started) }
            Wait-AsrTestMigrationPause -Seconds ([math]::Min([math]::Min($pauseSeconds * [math]::Pow(2, $attempt), $pauseLimitSeconds), $left))
            $attempt++
        }
    }
    if ([string]::IsNullOrEmpty([string]$cleanupJob) -or [string]::Equals([string]$cleanupJob, 'already-clean', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ state = 'skipped'; reason = 'no-pending-test-migration' } }

    try { $null = Wait-AsrJob -Context $bounded -JobId ([string]$cleanupJob) -VaultId $vaultId -TimeoutMinutes (& $minutesLeft) -PollSeconds $pollSeconds -DeadlineUtc $deadline -RequireSuccess }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'Asr.JobTimeout', [System.StringComparison]::Ordinal)) { throw (Build-AsrTestMigrationNotFinished -Label $label -JobName ([string]$cleanupJob) -Started $started) }
        throw
    }

    # The service accepted the cleanup and its job succeeded: the item must no longer wait for it. It is cleared when no job is pending on it, or when its test migration state is None.
    try { $after = Get-AsrMigrationItem -Context $bounded -VaultId $vaultId -ItemId $itemId }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'Asr.NotFound', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ state = 'removed'; reason = 'cleaned' } }
        throw
    }
    $still = Test-AsrPendingJob -Item (ConvertTo-AsrTestMigrationPendingItem -Summary $after) -JobId '' -Kind migration
    if ($still.Pending -and -not [string]::Equals([string]$after.TestMigrateState, 'None', [System.StringComparison]::Ordinal)) { throw (New-AsrError -ErrorId 'Asr.CleanupNotApplied') }
    [pscustomobject]@{ state = 'removed'; reason = 'cleaned' }
}
