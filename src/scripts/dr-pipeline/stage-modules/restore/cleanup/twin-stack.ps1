# Cleanup handler of the kind twin-stack (the one handler that the twin-fidelity group owns). The file holds only functions. A stack is proven by the exact name that its ref recorded,
# the tag drillId of the run, its managed groups and its group mode (Test-TwinStackOwner of TwinStack.psm1, the same proof that the operator script uses), never by a name prefix, and it is removed
# only through Remove-TwinStack, which sends the one stack delete of the group. The executor accepts a ref at subscription scope (a stack id) and cannot compare its group, so the source group and
# the protected groups are checked here. Each function imports its library inside its own body (the executor dot-sources this file from disk long after the module ended, from any working directory).

function Test-TwinStackProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'TwinStack.psm1') -ErrorAction Stop
    $sourceMember = $Context.PSObject.Properties['SourceCellRg']
    $source = $(if ($null -ne $sourceMember) { [string]$sourceMember.Value } else { '' })
    if ([string]::IsNullOrWhiteSpace($source)) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'no-source-group' } }
    $derived = Get-TwinStackExpected -Ref $Ref
    if ($null -eq $derived.Expected) { return [pscustomobject]@{ exists = $true; proven = $false; reason = $derived.Reason } }
    $read = Read-TwinStack -Context $Context -SubscriptionId $derived.SubscriptionId -StackName $derived.Expected.StackName
    if ($read.State -ceq 'absent') { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'not-found' } }
    if ($read.State -cne 'present') { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'stack-unreadable' } }
    $proof = Test-TwinStackOwner -Stack $read.Stack -Expected $derived.Expected -SourceCellRg $source
    [pscustomobject]@{ exists = $true; proven = [bool]$proof.Proven; reason = $proof.Reason }
}

function Remove-TwinStackResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'TwinStack.psm1') -ErrorAction Stop
    $derived = Get-TwinStackExpected -Ref $Ref
    if ($null -eq $derived.Expected) {
        throw [System.Management.Automation.ErrorRecord]::new([TwinStackCleanupFailed]::new('cleanup-failed', $derived.Reason, [string[]]@(), 'The ref does not prove a stack, so nothing is deleted.'), 'TwinStackCleanupFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    }
    $sourceMember = $Context.PSObject.Properties['SourceCellRg']
    $source = $(if ($null -ne $sourceMember) { [string]$sourceMember.Value } else { '' })
    if ([string]::IsNullOrWhiteSpace($source)) {
        throw [System.Management.Automation.ErrorRecord]::new([TwinStackCleanupFailed]::new('cleanup-failed', 'no-source-group', [string[]]@(), 'The context has no source group to compare with the managed list, so nothing is deleted.'), 'TwinStackCleanupFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    }
    Remove-TwinStack -Context $Context -Expected $derived.Expected -SourceCellRg $source
}
