# Cleanup handler of the kind sql-server (the provider azure-sql-restore): the logical SQL server that the provider creates for a restored database.
# The file holds only functions. A server is proven by the run-id tag through Test-DataRestoreRunProvenance (the one tag proof of the stage-module framework, behind the
# containment of this group) and removed only through Invoke-DataRestoreArmDelete (the one cleanup call of the stage-module framework, behind the same containment). The
# executor dot-sources this file long after the provider script ended, so each function imports the shared module in its own body.

function Test-SqlServerProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    Test-DataRestoreRunProvenance -Ref $Ref -Context $Context
}

function Remove-SqlServerResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'The one ShouldProcess of the removal is asked by Invoke-DataRestoreArmDelete, which gets -WhatIf from here: the switch is declared so that the -WhatIf of a caller reaches it and no call is made.')]
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    Invoke-DataRestoreArmDelete -Ref $Ref -ApiVersion (Get-DataRestoreApiVersion -Service 'azure-sql-restore') -Context $Context -WhatIf:$WhatIfPreference
}
