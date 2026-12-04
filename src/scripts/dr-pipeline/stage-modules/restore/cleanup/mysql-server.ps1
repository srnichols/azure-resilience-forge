# Cleanup handler of the kind mysql-server (the provider mysql-flex-restore). The file holds only functions. A restored MySQL flexible
# server is proven by the run-id tag through Test-DataRestoreRunProvenance (the thin wrapper of this group over Test-RunTagProvenance of the stage-module framework) and
# removed only through Invoke-DataRestoreArmDelete (the thin wrapper over Invoke-CleanupDelete, the one cleanup delete of the program). Each function
# imports the shared module inside its own body: the executor loads this file by dot-sourcing it long after the provider script ended.

function Test-MysqlServerProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    Test-DataRestoreRunProvenance -Ref $Ref -Context $Context
}

function Remove-MysqlServerResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'ShouldProcess is asked by Invoke-DataRestoreArmDelete, which receives -WhatIf from this function and makes no call at all under it.')]
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    $apiVersion = Get-DataRestoreApiVersion -Service 'mysql-flex-restore'
    Invoke-DataRestoreArmDelete -Ref $Ref -ApiVersion $apiVersion -Context $Context -WhatIf:$WhatIfPreference
}
