#Requires -Version 7.4

<#
.SYNOPSIS
    The mabs-restore provider: the optional restore of Azure Backup Server (MABS v4) backups. It is pre-flight only: no scriptable MABS restore is documented, so
    it creates nothing.

.DESCRIPTION
    Learn documents only the DPM cmdlet Restore-DPMRecoverableItem, and no MABS page names a restore script. The provider therefore answers the pre-flight,
    and a restore returns unavailable(customer-config) with the manual
    steps in a finding. Nothing is created, so no cleanup ref is ever recorded; the try and the finally have the shape of mars-restore (the executor is called only for an incomplete
    call that created something), and a pre-flight-only run never calls it.

    Pre-flight ids: mabs-version (below MABS v4 is unavailable), restore-host (an Azure VM that runs Windows Server 2022 or 2019, or an operator host, which the operator vouches
    for) and os (the MABS protection matrix: Linux guests are restored whole-VM only, so a files restore of one is outside it). Every result carries the info finding
    mabs-restore-optional. The options are mabsVersion, restoreHost { kind, resourceId } and sourceOs; a value is never repeated in a detail.

.PARAMETER Context
    The restore context of the stage.

.PARAMETER Options
    spec.restore.options.

.PARAMETER Preflight
    Answer { checks[] } and create nothing.
#>
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A command that is already visible (the executor's own session state, or a test that mocks it) is used as it is; only a missing one is imported, by an absolute path.
$libRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' 'lib'))
foreach ($dependency in @(
        @{ Command = 'Invoke-ScanAzRest'; Module = 'ScanEngine.Common' }
        @{ Command = 'Get-MarsHostVm'; Module = 'MarsRestore' }
        @{ Command = 'Invoke-RestoreCleanup'; Module = 'RestoreProvider' }
        @{ Command = 'New-ConnectCheck'; Module = 'ConnectCommon' }
    )) {
    if ($null -eq (Get-Command -Name $dependency.Command -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $libRoot ($dependency.Module + '.psm1')) -ErrorAction Stop
    }
}

$script:ProviderName = 'mabs-restore'
$script:MinimumVersion = [version]'4.0'
$script:ServerNamePattern = [regex]::new('(?<![0-9])(2019|2022)(?![0-9])', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

function Get-MabsOptionText {
    <#
    .SYNOPSIS
        One option as text, or $null when it is missing, not text or empty.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Table, [Parameter(Mandatory)][string]$Name)

    $value = $null
    if ($Table -is [System.Collections.IDictionary]) { if ($Table.Contains($Name)) { $value = $Table[$Name] } }
    elseif ($null -ne $Table) {
        $property = $Table.PSObject.Properties[$Name]
        if ($null -ne $property) { $value = $property.Value }
    }
    if ($value -is [string] -and $value.Length -gt 0) { return $value }
    $null
}

function Resolve-MabsOption {
    <#
    .SYNOPSIS
        The options of a call, checked: { Ok, Reason, Detail } when one is missing or malformed, else the values. The detail names the option and never its value.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][hashtable]$Table)

    $fail = { param([string]$Detail) [pscustomobject][ordered]@{ Ok = $false; Reason = 'customer-config'; Detail = $Detail } }
    $versionText = Get-MabsOptionText -Table $Table -Name 'mabsVersion'
    if ($null -eq $versionText -or $versionText -cnotmatch '^[0-9]+(\.[0-9]+){1,3}\z') { return (& $fail 'The option mabsVersion needs the version of the MABS server, for example 4.0.1234.0.') }
    $hostOption = $(if ($null -ne $Table -and $Table.ContainsKey('restoreHost')) { $Table['restoreHost'] } else { $null })
    $kind = Get-MabsOptionText -Table $hostOption -Name 'kind'
    $hostId = Get-MabsOptionText -Table $hostOption -Name 'resourceId'
    if ($null -eq $kind -or @('azure-vm', 'operator') -cnotcontains $kind -or $null -eq $hostId) { return (& $fail 'The option restoreHost needs a kind (azure-vm or operator) and a resourceId.') }
    $os = Get-MabsOptionText -Table $Table -Name 'sourceOs'
    if ($null -eq $os) { return (& $fail 'The option sourceOs needs the operating system of the protected source: windows or linux.') }
    [pscustomobject][ordered]@{ Ok = $true; Version = [version]$versionText; HostKind = $kind; HostResourceId = $hostId; SourceOs = $os }
}

function Get-MabsCheck {
    <#
    .SYNOPSIS
        The pre-flight checks in order (mabs-version, restore-host, os), reads only, never throwing.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Option)

    $checks = [System.Collections.Generic.List[pscustomobject]]::new()
    $belowMinimum = $Option.Version -lt $script:MinimumVersion
    $checks.Add((New-ConnectCheck -Id 'mabs-version' -State $(if ($belowMinimum) { 'unavailable' } else { 'pass' }) -Reason $(if ($belowMinimum) { 'below-mabs-v4' } else { '' })))

    $hostReason = ''
    if ($Option.HostKind -ceq 'azure-vm') {
        try {
            $hostVm = Get-MarsHostVm -Context $Context -HostResourceId $Option.HostResourceId
            if ($hostVm.OsType -cne 'Windows' -or -not $hostVm.Running) { $hostReason = 'not-running-windows' }
            elseif ($null -eq $hostVm.OsName -or -not $script:ServerNamePattern.IsMatch($hostVm.OsName)) { $hostReason = 'not-server-2019-or-2022' }
        }
        catch { $hostReason = 'host-unreadable' }
    }
    $checks.Add((New-ConnectCheck -Id 'restore-host' -State $(if ($hostReason.Length -gt 0) { 'unavailable' } else { 'pass' }) -Reason $(if ($hostReason.Length -gt 0) { $hostReason } elseif ($Option.HostKind -ceq 'operator') { 'not-applicable' } else { '' })))

    $inMatrix = $Option.SourceOs -ceq 'windows'
    $osReason = $(if ($Option.SourceOs -ceq 'linux') { 'linux-whole-vm-only' } else { 'outside-matrix' })
    $checks.Add((New-ConnectCheck -Id 'os' -State $(if ($inMatrix) { 'pass' } else { 'unavailable' }) -Reason $(if ($inMatrix) { '' } else { $osReason })))
    $checks.ToArray()
}

function New-MabsFinding {
    <#
    .SYNOPSIS
        One stage finding of this provider (category recovery, severity info), bounded and without a secret.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Remediation)

    [pscustomobject][ordered]@{ id = $Id; severity = 'info'; category = 'recovery'; title = (ConvertTo-ConnectBoundedText -Text $Title -MaxChars 300); remediation = (ConvertTo-ConnectBoundedText -Text $Remediation -MaxChars 1000) }
}

function Get-ContextRef {
    <#
    .SYNOPSIS
        The cleanup refs that the context holds now (nothing when it holds none).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $restore = $Context.PSObject.Properties['Restore']
    if ($null -eq $restore -or $null -eq $restore.Value -or $null -eq $restore.Value.PSObject.Properties['CleanupRefs']) { return }
    $restore.Value.CleanupRefs | Where-Object { $null -ne $_ }
}

# ---- pre-flight ----

if ($Preflight) {
    try {
        $resolved = Resolve-MabsOption -Table $Options
        if (-not $resolved.Ok) { return [pscustomobject]@{ checks = @(New-ConnectCheck -Id $resolved.Reason -State 'unavailable' -Reason $resolved.Detail) } }
        return [pscustomobject]@{ checks = @(Get-MabsCheck -Context $Context -Option $resolved) }
    }
    catch {
        return [pscustomobject]@{ checks = @(New-ConnectCheck -Id 'engine-error' -State 'unavailable' -Reason 'engine-error') }
    }
}

# ---- the restore: no scriptable MABS restore is documented, so it answers unavailable and creates nothing ----

$requestedAt = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
$known = [System.Collections.Generic.HashSet[string]]::new([string[]]@(Get-ContextRef -Context $Context | ForEach-Object { [string]$_.resourceId }), [System.StringComparer]::OrdinalIgnoreCase)
$completed = $false
$failure = $null
$check = @()
$mineRef = @()
$findings = [System.Collections.Generic.List[object]]::new()
$findings.Add((New-MabsFinding -Id 'mabs-restore-optional' -Title 'MABS restore is optional: it needs Microsoft Azure Backup Server (MABS) v4 on a dedicated Windows Server 2022 or 2019 machine' `
        -Remediation 'Where the backups are MARS backups use mars-restore. A MABS restore is done by hand on the MABS server (the console, or the DPM cmdlet Restore-DPMRecoverableItem), because no scriptable MABS restore is documented.'))
try {
    $resolved = Resolve-MabsOption -Table $Options
    if (-not $resolved.Ok) { $failure = [pscustomobject][ordered]@{ reason = $resolved.Reason; detail = $resolved.Detail } }
    else {
        $check = @(Get-MabsCheck -Context $Context -Option $resolved)
        $first = @($check | Where-Object { $_.state -ceq 'unavailable' }) | Select-Object -First 1
        if ($null -ne $first) { $failure = [pscustomobject][ordered]@{ reason = [string]$first.id; detail = ('The pre-flight check {0} is unavailable: {1}.' -f $first.id, $first.reason) } }
        else {
            $failure = [pscustomobject][ordered]@{ reason = 'customer-config'; detail = 'No scriptable restore of MABS backups is documented, so nothing was created: follow the manual steps in the finding mabs-manual-steps.' }
            $findings.Add((New-MabsFinding -Id 'mabs-manual-steps' -Title 'Restore the items by hand on the MABS server and copy them to the twin' `
                    -Remediation 'On the MABS server recover the items of the recovery point to a folder, with the console or with Restore-DPMRecoverableItem; copy the folder to the staging container of the twin with azcopy and Microsoft Entra authentication; then remove the folder.'))
        }
    }
}
catch {
    $failure = [pscustomobject][ordered]@{ reason = 'engine-error'; detail = ConvertTo-ConnectBoundedText -Text ('The call stopped on {0}.' -f $(if ($_.Exception.GetType().Name -cmatch '^[A-Za-z]{1,60}\z') { $_.Exception.GetType().Name } else { 'an error' })) -MaxChars 300 }
}
finally {
    $mineRef = @(Get-ContextRef -Context $Context | Where-Object { -not $known.Contains([string]$_.resourceId) })
    if (-not $completed -and $mineRef.Count -gt 0) { $null = Invoke-RestoreCleanup -CleanupRefs $mineRef -Context $Context -WhatIf:$false -Confirm:$false }
}

# When a pre-flight check is unavailable, the request time is null as well.
$stamp = $(if (@($check | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) { $null } else { $requestedAt })
New-MarsRestoreResult -ProviderId $script:ProviderName -RecoveryPoint $null -RestoredRef $null -CleanupRef $mineRef -Check $check -HostResult $null -RequestedAt $stamp -Finding $findings.ToArray() -Failure $failure
