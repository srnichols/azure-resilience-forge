# Cleanup handler of the kind postgres-server. The file holds only functions. A restored PostgreSQL flexible server is proven to belong to the run by the
# run-id tag that Test-DataRestoreRunProvenance of the shared module of the data-service-restore group reads through the Tags API, and it is removed through the one delete path of the stage-module framework (Invoke-CleanupDelete)
# that Invoke-DataRestoreArmDelete wraps with the checks of this group: the write target, the type of the id against the kind, and the proof. A server that is not proven this run's
# is not touched, and a server that is gone is skipped. Each function imports the shared module in its own body, from the folder of this file, as the stage-module framework's executor loads the file.
# Remove-PostgresServerResource declares SupportsShouldProcess and hands -WhatIf on to Invoke-DataRestoreArmDelete, so that a call of its own under -WhatIf makes no call at all.

function Test-PostgresServerProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    Test-DataRestoreRunProvenance -Ref $Ref -Context $Context
}

function Remove-PostgresServerResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'The one ShouldProcess question of the removal is asked by Invoke-DataRestoreArmDelete, which receives -WhatIf from this function; a second question here would ask twice for each ref.')]
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    Invoke-DataRestoreArmDelete -Ref $Ref -ApiVersion (Get-DataRestoreApiVersion -Service 'postgres-flex-restore') -Context $Context -WhatIf:$WhatIfPreference
}
