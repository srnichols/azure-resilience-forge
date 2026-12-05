# Cleanup handler of the kind aks-cluster. The file holds only functions. A cluster is proven by the run-id tag through
# Test-DataRestoreRunProvenance of DataServiceRestore.Common (the thin wrapper over Test-RunTagProvenance of the stage-module framework, with the containment of this group) and
# removed only through Invoke-DataRestoreArmDelete of the same module (the thin wrapper over Invoke-CleanupDelete): this file sends no removal of its own, polls
# nothing and compares no tag. Deleting a cluster deletes its node resource group, so the handler reads the name of that group before the
# delete and, once the delete has completed, makes one plain read of the cluster and one of that group: only when both find nothing is the cluster removed.
# Every message that it throws is fixed text, so a failure names no id and no group. Each of the two functions imports the shared module in its own body, because
# the executor loads this file by dot-sourcing it long after the provider ended.

function Read-AksCleanupResource {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiVersion
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
    try { $body = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $Path, $ApiVersion) -Method GET }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ exists = $false; body = $null } }
        throw
    }
    [pscustomobject]@{ exists = $true; body = $body }
}

function Test-AksClusterProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    Test-DataRestoreRunProvenance -Ref $Ref -Context $Context
}

function Remove-AksClusterResource {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    $clusterId = [string]$Ref.resourceId
    if (-not $PSCmdlet.ShouldProcess($clusterId, 'Remove the cluster and read back that its node resource group is gone')) { return }

    # A source-side id, a group-level id and an id outside the twin group are refused here, before the first read (the delete wrapper refuses them again).
    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $clusterId
    $clusterVersion = Get-DataRestoreApiVersion -Service 'aks-cluster'
    $groupVersion = Get-DataRestoreApiVersion -Service 'resources'

    $before = Read-AksCleanupResource -Context $Context -Path $clusterId -ApiVersion $clusterVersion
    if (-not $before.exists) { return [pscustomobject]@{ state = 'skipped'; reason = 'not-found' } }
    $nodeGroup = $null
    if ($null -ne $before.body) {
        $properties = $before.body.PSObject.Properties['properties']
        $member = $(if ($null -ne $properties -and $null -ne $properties.Value) { $properties.Value.PSObject.Properties['nodeResourceGroup'] } else { $null })
        if ($null -ne $member) { $nodeGroup = $member.Value }
    }
    if ($nodeGroup -isnot [string] -or -not [regex]::IsMatch($nodeGroup, '\A[A-Za-z0-9._()-]{1,90}\z') -or $nodeGroup.EndsWith('.', [System.StringComparison]::Ordinal)) {
        throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('The cluster names no node resource group that can be read back, so it is not removed.'), 'AksNodeResourceGroupUnknown', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
    }

    $outcome = Invoke-DataRestoreArmDelete -Ref $Ref -ApiVersion $clusterVersion -Context $Context

    $after = Read-AksCleanupResource -Context $Context -Path $clusterId -ApiVersion $clusterVersion
    if ($after.exists) {
        throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('The cluster still exists after its delete completed.'), 'AksClusterRemains', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    }
    $groupPath = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $nodeGroup
    $group = Read-AksCleanupResource -Context $Context -Path $groupPath -ApiVersion $groupVersion
    if ($group.exists) {
        throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('The node resource group of the removed cluster still exists.'), 'AksNodeResourceGroupRemains', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    }
    $outcome
}
