# Cleanup handler of the kind private-dns-zone (shared by the groups that create private DNS zones). The file holds only
# functions. A zone is proven by the run-id tag on the zone through Test-RunTagProvenance of RestoreProvider. Its removal lists the virtual network
# links of the zone and deletes each one, waiting for it, BEFORE the zone, because the service refuses to delete a zone that still has a link; every
# delete goes through Invoke-CleanupDelete of RestoreProvider. A zone that is not proven is not touched: no link is listed and nothing is deleted.

function Get-PrivateDnsZoneApiVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    '2018-09-01'
}

function Test-PrivateDnsZoneResourceId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    [regex]::IsMatch([string]$ResourceId, '/providers/Microsoft\.Network/privateDnsZones/[^/]+\z', $options)
}

function Get-PrivateDnsZoneLinkId {
    <#
    .SYNOPSIS
        The ids that the service lists as virtual network links of a zone (the value member of the listing), as an array of strings.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$Listing)

    $ids = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $Listing) {
        $valueMember = $Listing.PSObject.Properties['value']
        if ($null -ne $valueMember -and $null -ne $valueMember.Value) {
            foreach ($link in @($valueMember.Value)) {
                $idMember = $link.PSObject.Properties['id']
                $ids.Add($(if ($null -ne $idMember) { [string]$idMember.Value } else { '' }))
            }
        }
    }
    , $ids.ToArray()
}

function Test-PrivateDnsZoneProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    if (-not (Test-PrivateDnsZoneResourceId -ResourceId ([string]$Ref.resourceId))) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-type' } }
    Test-RunTagProvenance -Ref $Ref -Context $Context
}

function Remove-PrivateDnsZoneResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
    $zoneId = [string]$Ref.resourceId
    $proof = Test-PrivateDnsZoneProvenance -Ref $Ref -Context $Context
    if (-not $proof.exists) { return [pscustomobject]@{ state = 'skipped'; reason = 'not-found' } }
    if (-not $proof.proven) { throw [System.InvalidOperationException]::new('The zone is not proven to belong to this run, so nothing was touched.') }
    $apiVersion = Get-PrivateDnsZoneApiVersion
    $linkPrefix = $zoneId + '/virtualNetworkLinks/'
    $listed = 0
    do {
        $linkIds = Get-PrivateDnsZoneLinkId -Listing (Invoke-ScanAzRest -Context $Context -Uri ('{0}/virtualNetworkLinks?api-version={1}' -f $zoneId, $apiVersion))
        foreach ($linkId in $linkIds) {
            if (-not $linkId.StartsWith($linkPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw [System.InvalidOperationException]::new('The service listed a virtual network link outside the zone, so nothing was removed.')
            }
            $null = Invoke-CleanupDelete -ResourceId $linkId -ApiVersion $apiVersion -Context $Context
        }
        $listed++
        if ($listed -ge 50 -and $linkIds.Count -gt 0) { throw [System.InvalidOperationException]::new('The zone still lists virtual network links after 50 rounds, so it was not deleted.') }
    } while ($linkIds.Count -gt 0)
    Invoke-CleanupDelete -ResourceId $zoneId -ApiVersion $apiVersion -Context $Context
}
