# Cleanup handler of the kind sql-vm-database (the handler of sql-vm-restore). The file holds only functions.
#
# A database, or the files, that Azure Backup restores inside a twin VM is no Azure resource: it cannot carry a tag, it has no delete call of its own, and it
# goes away with the twin VM when the twin is removed (the TTL of the twin, or the sweeper). So this handler never deletes. It does two things:
#   - Test-SqlVmDatabaseProvenance proves the ref by group membership plus the name or path that this run chose (the twin's VMs carry no
#     drillId, so no tag is read, and Test-DataRestoreRunProvenance is not used for this kind): the VM of the ref lies in this run's twin group (the
#     containment of Assert-DataRestoreWriteTarget, which reads no Azure), and the ref holds either the database name <source>_forge_<hash of the run id>
#     that sql-vm-restore chose or the path that options.filesPath of the manifest of this run names.
#   - Remove-SqlVmDatabaseResource answers skipped / removed-with-parent and makes no call at all.
# The executor of the stage-module framework (Invoke-RestoreCleanup) checks the run id, the subscription and the source CELL group of the ref before it asks this handler, and
# it never calls Remove- for a ref that Test- did not prove. Each of the two functions imports the shared module inside its own body (the
# executor loads this file by dot-sourcing it long after the provider ended and imports no lib for a handler).

function Get-SqlVmDatabaseRunHash {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$RunId)

    # The first 10 lower-case hexadecimal digits of the SHA-256 of the UTF-8 run id: the hash of New-DataRestoreName, which has no kind for a database in a VM.
    $digest = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($RunId))
    [System.Convert]::ToHexString($digest).ToLowerInvariant().Substring(0, 10)
}

function Test-SqlVmDatabaseVmId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    # /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Compute/virtualMachines/<name>: nine segments, the fixed words compared ordinally
    # without regard to letter case, as Azure compares ids.
    $segment = ([string]$ResourceId).Split('/')
    if ($segment.Count -ne 9) { return $false }
    $ignoreCase = [System.StringComparison]::OrdinalIgnoreCase
    if ($segment[0].Length -ne 0 -or $segment[2].Length -eq 0 -or $segment[4].Length -eq 0 -or $segment[8].Length -eq 0) { return $false }
    [string]::Equals($segment[1], 'subscriptions', $ignoreCase) -and [string]::Equals($segment[3], 'resourceGroups', $ignoreCase) -and
    [string]::Equals($segment[5], 'providers', $ignoreCase) -and [string]::Equals($segment[6], 'Microsoft.Compute', $ignoreCase) -and
    [string]::Equals($segment[7], 'virtualMachines', $ignoreCase)
}

function Test-SqlVmDatabaseProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop

    # A database or files inside a VM cannot go missing on their own and no read of the VM is made here: the ref exists as long as its twin does.
    $resourceId = [string]$Ref.resourceId
    try { Assert-DataRestoreWriteTarget -Context $Context -ResourceId $resourceId }
    catch {
        # The reason of a typed refusal (invalid-id, group-level, outside-twin-subscription, source-protected, outside-twin-group) is a closed token.
        $refusal = $_.Exception.PSObject.Properties['Reason']
        $token = $(if ($null -ne $refusal) { [string]$refusal.Value } else { '' })
        if (-not [regex]::IsMatch($token, '\A[a-z0-9][a-z0-9-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $token = 'proof-unavailable' }
        return [pscustomobject]@{ exists = $true; proven = $false; reason = $token }
    }
    if (-not (Test-SqlVmDatabaseVmId -ResourceId $resourceId)) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-type' } }

    $nameProperty = $Ref.PSObject.Properties['databaseName']
    $pathProperty = $Ref.PSObject.Properties['path']
    if ($null -ne $nameProperty -and $null -ne $pathProperty) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'ambiguous-proof' } }
    if ($null -eq $nameProperty -and $null -eq $pathProperty) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'no-proof' } }

    if ($null -ne $nameProperty) {
        # The name that this run chose ends with _forge_ and the hash of its run id, after a source part of letters, digits and underscores.
        $runIdProperty = $Context.PSObject.Properties['RunId']
        $runId = $(if ($null -ne $runIdProperty) { [string]$runIdProperty.Value } else { '' })
        $hash = Get-SqlVmDatabaseRunHash -RunId $runId
        $name = $nameProperty.Value
        $chosen = $name -is [string] -and [regex]::IsMatch($name, '\A[A-Za-z0-9_]{1,111}_forge_' + $hash + '\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        if (-not $chosen) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'name-not-chosen' } }
        return [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
    }

    # The path that this run chose is options.filesPath of the manifest of the run, compared exactly: a path that differs by a letter case, a trailing
    # separator or an invisible character is another path.
    $configured = $Context
    foreach ($segmentName in 'Manifest', 'spec', 'restore', 'options', 'filesPath') {
        if ($null -eq $configured) { break }
        if ($configured -is [System.Collections.IDictionary]) { $configured = $(if ($configured.Contains($segmentName)) { $configured[$segmentName] } else { $null }) }
        else {
            $member = $configured.PSObject.Properties[$segmentName]
            $configured = $(if ($null -ne $member) { $member.Value } else { $null })
        }
    }
    $path = $pathProperty.Value
    $isChosen = $path -is [string] -and $path.Length -gt 0 -and $configured -is [string] -and [string]::Equals($path, $configured, [System.StringComparison]::Ordinal)
    if (-not $isChosen) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'path-not-chosen' } }
    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
}

function Remove-SqlVmDatabaseResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The pinned signature of a handler has Ref and Context.')]
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop

    # Nothing is removed: the database or the files go away with the twin VM. The question is asked so that the signature of a handler with ShouldProcess is
    # honest, and the answer is the same either way.
    [void]$PSCmdlet.ShouldProcess([string]$Ref.resourceId, 'Leave the restored database or files to go away with the twin VM')
    [pscustomobject]@{ state = 'skipped'; reason = 'removed-with-parent' }
}
