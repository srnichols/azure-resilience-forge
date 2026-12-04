# Mock cleanup handler of the kind suite-vm-database (tests only; suite v2.1): the ref of a restore whose result is a database INSIDE a virtual machine of the twin that existed before
# the run, shaped like the handler of a SQL Server on a virtual machine provider. The kind has the neutral prefix suite- (suite v2.3), which no real provider can own: a core handler of a real kind
# would be run by the framework's own cleanup instead of this one. The ref names the machine (its resourceId is the id of the machine) and its proof holds databaseName and
# requestedAt (an ISO 8601 UTC instant that the provider read before the restore request) and, once the request was answered, jobId. The machine is not the restore's: it belongs to the twin and goes
# with the twin group at the end of the drill, so this handler removes no resource of ARM and sends no call. It proves the ref by the database name that the provider recorded, and a ref that carries
# none proves nothing, so the handler reports that nothing exists. The file holds only functions.

function Get-SuiteVmDatabaseProof {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][string]$Name
    )

    foreach ($property in $Ref.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return $property.Value }
    }
    $null
}

function Test-SuiteVmDatabaseProvenance {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The pinned signature of a handler has Ref and Context.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $database = Get-SuiteVmDatabaseProof -Ref $Ref -Name 'databaseName'
    if ($database -isnot [string] -or [string]::IsNullOrEmpty($database)) { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'no-database' } }
    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
}

function Remove-SuiteVmDatabaseResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The pinned signature of a handler has Ref and Context.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    [pscustomobject]@{ state = 'skipped'; reason = 'removed-with-the-twin-vm' }
}
