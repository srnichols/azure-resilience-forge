#Requires -Version 7.4

# The reader of the one copy of the defaults matrix of the five modules of the replication-restore group (defaults-proposal.json, next to this file) for every test that pins the defaults of a descriptor: the
# matrix is written once, and the tests of the descriptors compare with it. Dot-source it; it holds no state
# but the path of the file.

Set-StrictMode -Version Latest

$script:DefaultsProposalPath = Join-Path $PSScriptRoot 'defaults-proposal.json'

function Get-ProposedDefaultRow {
    # The proposed row of one module in every CELL type: a hashtable by CELL type of @{ enabled; mode; required }. A module that the proposal does not name in some CELL type is an error, not an empty row.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Id)
    $proposal = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:DefaultsProposalPath)) -AsHashtable -Depth 20
    $row = @{}
    foreach ($type in @($proposal['byCellType'].Keys)) {
        if (-not $proposal['byCellType'][$type].ContainsKey($Id)) { throw "The defaults proposal has no row of the module '$Id' in the CELL type '$type'." }
        $row[[string]$type] = $proposal['byCellType'][$type][$Id]
    }
    $row
}
