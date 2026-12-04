# Cleanup handler of the kind cosmos-account. The file holds only functions. An account is proven by the run-id tag on the account
# (Test-DataRestoreRunProvenance of DataServiceRestore.Common, a thin wrapper over the one tag proof of the stage-module framework) and removed by Invoke-DataRestoreArmDelete,
# which checks that the id is a Cosmos DB account of the twin group, proves it once more and makes the one call of the cleanup executor,
# Invoke-CleanupDelete. The delete of a Cosmos DB account is asynchronous: Invoke-CleanupDelete reads the account until it is gone, so this handler waits for
# nothing itself. An untagged account, another run's account, the source account and an id of a group are never removed.

function Test-CosmosAccountProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    Test-DataRestoreRunProvenance -Ref $Ref -Context $Context
}

function Remove-CosmosAccountResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'The question belongs to Invoke-DataRestoreArmDelete, which asks ShouldProcess itself and receives -WhatIf from here.')]
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    Invoke-DataRestoreArmDelete -Ref $Ref -ApiVersion (Get-DataRestoreApiVersion -Service 'cosmos-restore') -Context $Context -WhatIf:$WhatIfPreference
}
