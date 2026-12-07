#Requires -Version 7.4

<#
.SYNOPSIS
    The library of the mars-restore provider: the source of a restore, its pre-flight, the recovery point, the host transport, the host staging report
    and the restore-provider result.

.DESCRIPTION
    Exports Resolve-MarsRestoreSource, Test-MarsRestorePrerequisite, Get-MarsRecoveryPoint, Invoke-ConnectHostScript, New-MarsHostStagingReport, New-MarsRestoreResult and
    the helpers Get-MarsDefaultStagingRoot, New-MarsFinding, Get-MarsStagingContainer, Get-MarsRoleDefinitionId, Get-MarsSecretScope and Read-MarsHostResultFile. The provider
    script keeps the order of work (the cleanup ref before the creation call, the try and the finally); this module holds the reads and the shapes. It sends no deletion of
    any kind and holds no function that builds container metadata: the metadata is what the shared ConvertTo-ContainerMetadata helper returns for the run tags, and the provider script
    calls it. The result lists no canonical measurement: ConvertTo-RestoreModuleResult derives restore.requested, restore.job.started, restore.job.completed,
    restore.data.ready, restore.job.duration, restore.recoverypoint.created and restore.recoverypoint.age from the timing members, so a provider that listed them again
    would count every one twice.

    Vault calls are GET only. The one write family of the azure-vm transport is the Run Command POST toward the restore host, after Assert-NotProtectedResource. An operator
    host gets no call: the provider only records it.

    A typed error is a terminating ErrorRecord whose FullyQualifiedErrorId is its name; the builder is the one that ConnectCommon.psm1 exports.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')
Import-Module (Join-Path $PSScriptRoot 'ConnectCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'RestorePreflight.psm1')

$script:Ordinal = [System.StringComparison]::Ordinal
$script:OrdinalIgnoreCase = [System.StringComparison]::OrdinalIgnoreCase
$script:CaseSensitive = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:CaseInsensitive = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase

# The documented default of -StagingRoot in MarsHostRestore.ps1: one constant, compared with the script's own default by a test.
$script:DefaultStagingRoot = 'C:\ProgramData\ForgeConnect\restore-staging'
# The operator installs the host script on the restore host; the Run Command action runs it from there.
$script:HostScriptPath = 'C:\ProgramData\ForgeConnect\MarsHostRestore.ps1'
# The Microsoft.Compute and Key Vault data-plane api-versions are the keys compute and keyvaultdata of Get-ConnectApiVersion; MarsHostRestore.ps1, a self-contained Windows PowerShell 5.1 file, keeps its own copy of the second, and a test pins the two equal.
$script:KeyVaultResource = 'https://vault.azure.net'
$script:MaxHostResultBytes = 8192
$script:MaxDetailChars = 300
$script:ProviderId = 'mars-restore'
$script:ProviderVersion = '1.0.0'

$script:VaultIdPattern = [regex]::new('^/subscriptions/[0-9A-Za-z-]+/(?i:resourceGroups)/[0-9A-Za-z._-]{1,90}/(?i:providers/Microsoft\.RecoveryServices/vaults)/[0-9A-Za-z-]{2,50}\z', $script:CaseSensitive)
$script:AccountIdPattern = [regex]::new('^/subscriptions/(?<sub>[0-9A-Za-z-]+)/(?i:resourceGroups)/(?<group>[0-9A-Za-z._-]{1,90})/(?i:providers/Microsoft\.Storage/storageAccounts)/(?<name>[a-z0-9]{3,24})\z', $script:CaseSensitive)
$script:VmIdPattern = [regex]::new('^/subscriptions/[0-9A-Za-z-]+/(?i:resourceGroups)/[0-9A-Za-z._-]{1,90}/(?i:providers/Microsoft\.Compute/virtualMachines)/(?<name>[0-9A-Za-z._-]{1,64})\z', $script:CaseSensitive)
$script:GuidPattern = [regex]::new('^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z', $script:CaseSensitive)
$script:SecretUriPattern = [regex]::new('^https://(?<vault>[a-z0-9-]{3,24})\.vault\.azure\.net/secrets/(?<name>[0-9A-Za-z-]{1,127})(/[0-9a-f]{32})?\z', $script:CaseSensitive)
$script:RoleNamePattern = [regex]::new('^[A-Za-z0-9 ._-]{1,128}\z', $script:CaseSensitive)
$script:AbsentCode = [string[]]@('ContainerNotFound', 'StorageAccountNotFound', 'ResourceGroupNotFound', 'ResourceNotFound')
$script:HostState = [string[]]@('ok', 'completed', 'failed', 'unavailable', 'whatif')
$script:ReasonToken = [regex]::new('^[a-z0-9][a-z0-9-]{0,63}\z', $script:CaseSensitive)
$script:RunIdPattern = [regex]::new('^dr-[0-9]{8}-[0-9a-f]{8}\z', $script:CaseSensitive)
$script:AbsolutePathPattern = [regex]::new('^(?:[A-Za-z]:\\|\\\\[^\\/?*"<>|]+\\[^\\/?*"<>|]+)[^?*"<>|]*\z', $script:CaseSensitive)
# The characters that end a single-quoted string in PowerShell: the apostrophe and the four typographic single quotes U+2018, U+2019, U+201A and U+201B (the tokenizer takes each of them for a
# single quote, and two of them in a row for one quote of the text). A value that holds one of them leaves its quotes unless the mark is doubled.
$script:SingleQuoteMark = [regex]::new('[\u0027\u2018\u2019\u201A\u201B]', $script:CaseSensitive)
# CR, LF and NUL end a line of the script or the text of an argument: no value of the host command line may hold one.
$script:LineBreakMark = [regex]::new('[\r\n\x00]', $script:CaseSensitive)

function Get-MarsMember {
    <#
    .SYNOPSIS
        One member of an object or a dictionary as it is stored: a list of one item stays a list (the pipeline would turn it into its item).
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-MarsList {
    <#
    .SYNOPSIS
        The items of one list member, unrolled: a list of one item stays one item, nothing is an empty list. (Get-MarsMember keeps a list whole, which is what a caller that wraps
        the answer in @() must not get.)
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $value = Get-MarsMember -InputObject $InputObject -Name $Name
    if ($null -eq $value) { return }
    $value
}

function Get-MarsText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -is [string] -and $Value.Length -gt 0) { return $Value }
    $null
}

function ConvertTo-MarsUtcText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -isnot [string]) { return $null }
    $parsed = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }
    $null
}

function Get-MarsDefaultStagingRoot {
    <#
    .SYNOPSIS
        The default staging root on the restore host, the one constant that the host script's -StagingRoot default must equal.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $script:DefaultStagingRoot
}

function New-MarsFinding {
    <#
    .SYNOPSIS
        One well-formed stage finding { id, severity, category, title, resourceRef?, remediation? } of this provider. No value that a secret could hold goes in.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('critical', 'high', 'medium', 'low', 'info')][string]$Severity,
        [Parameter(Mandatory)][string]$Title,
        [string]$ResourceRef,
        [string]$Remediation
    )

    $finding = [ordered]@{ id = $Id; severity = $Severity; category = 'recovery'; title = (ConvertTo-ConnectBoundedText -Text $Title -MaxChars 300) }
    if (-not [string]::IsNullOrEmpty($ResourceRef)) { $finding['resourceRef'] = (ConvertTo-ConnectBoundedText -Text $ResourceRef -MaxChars 300) }
    if (-not [string]::IsNullOrEmpty($Remediation)) { $finding['remediation'] = (ConvertTo-ConnectBoundedText -Text $Remediation -MaxChars 1000) }
    [pscustomobject]$finding
}

function Resolve-MarsRestoreSource {
    <#
    .SYNOPSIS
        The options of a restore, checked: { Ok, Reason, Detail } when something is missing, and the resolved values when it is complete.

    .DESCRIPTION
        sourceVaultId, else the single vault of the source group of the context (one read through Invoke-ScanAzGraph; none or several is unavailable(customer-config) naming the
        option). restoreHost {kind: azure-vm or operator, resourceId, principalId} is required, else unavailable(restore-host). items is an array of absolute source paths (strings,
        no wildcard, no dot-dot) and targetStorageAccountId the storage account of the twin group (another group is unavailable(target-group)), else unavailable(customer-config).
        The detail names the option, never its value. options.timeoutMinutes is not resolved here: the stage orchestrator gives the module a Context.DeadlineUtc of its start plus
        that option (15 minutes when it has none), and every call of the engine stops at it. The context carries the production resource group as SourceCellRg, the member
        that the shared guard reads.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowNull()][object]$Options
    )

    $fail = { param([string]$Reason, [string]$Detail) [pscustomobject][ordered]@{ Ok = $false; Reason = $Reason; Detail = $Detail } }
    $vaultId = Get-MarsText -Value (Get-MarsMember -InputObject $Options -Name 'sourceVaultId')
    if ($null -eq $vaultId) {
        $group = Get-MarsText -Value (Get-MarsMember -InputObject $Context -Name 'SourceCellRg')
        if ($null -eq $group -or $group -cnotmatch '^[0-9A-Za-z._-]{1,90}\z') { return (& $fail 'customer-config' 'Name the option sourceVaultId: the context holds no source group to find the vault in.') }
        $query = "resources | where type =~ 'microsoft.recoveryservices/vaults' | where resourceGroup =~ '$group' | project id"
        $found = Invoke-ScanAzGraph -Context $Context -Query $query
        $rows = @($found.Rows)
        if ($found.Truncated -or $rows.Count -ne 1) { return (& $fail 'customer-config' 'Name the option sourceVaultId: the source group holds no single recovery vault.') }
        $vaultId = Get-MarsText -Value (Get-MarsMember -InputObject $rows[0] -Name 'id')
    }
    if ($null -eq $vaultId -or -not $script:VaultIdPattern.IsMatch($vaultId)) { return (& $fail 'customer-config' 'The option sourceVaultId is not the resource id of a recovery vault.') }

    $hostOption = Get-MarsMember -InputObject $Options -Name 'restoreHost'
    $kind = Get-MarsText -Value (Get-MarsMember -InputObject $hostOption -Name 'kind')
    $hostId = Get-MarsText -Value (Get-MarsMember -InputObject $hostOption -Name 'resourceId')
    $principal = Get-MarsText -Value (Get-MarsMember -InputObject $hostOption -Name 'principalId')
    if ($null -eq $kind -or @('azure-vm', 'operator') -cnotcontains $kind -or $null -eq $hostId -or $null -eq $principal -or -not $script:GuidPattern.IsMatch($principal)) {
        return (& $fail 'restore-host' 'The option restoreHost needs a kind (azure-vm or operator), a resourceId and a principalId.')
    }
    if ($kind -ceq 'azure-vm' -and -not $script:VmIdPattern.IsMatch($hostId)) { return (& $fail 'restore-host' 'The option restoreHost of kind azure-vm needs the resource id of a virtual machine.') }

    $items = Get-MarsMember -InputObject $Options -Name 'items'
    $itemList = @($items | Where-Object { $true })
    $itemsOk = $items -is [System.Array] -and $itemList.Count -gt 0
    foreach ($item in $itemList) {
        if ($item -isnot [string] -or -not $script:AbsolutePathPattern.IsMatch($item) -or $item.Contains('..') -or $item.IndexOfAny([char[]]@('*', '?')) -ge 0) { $itemsOk = $false }
    }
    if (-not $itemsOk) { return (& $fail 'customer-config' 'The option items needs a list of absolute source paths without a wildcard or a dot-dot segment.') }

    $accountId = Get-MarsText -Value (Get-MarsMember -InputObject $Options -Name 'targetStorageAccountId')
    $accountMatch = $(if ($null -eq $accountId) { $null } else { $script:AccountIdPattern.Match($accountId) })
    if ($null -eq $accountMatch -or -not $accountMatch.Success) { return (& $fail 'customer-config' 'The option targetStorageAccountId is not the resource id of a storage account.') }
    $twin = Get-MarsMember -InputObject $Context -Name 'Twin'
    $twinGroup = Get-MarsText -Value (Get-MarsMember -InputObject $twin -Name 'ResourceGroup')
    $twinSubscription = Get-MarsText -Value (Get-MarsMember -InputObject $twin -Name 'SubscriptionId')
    $inTwinGroup = $null -ne $twinGroup -and [string]::Equals($accountMatch.Groups['group'].Value, $twinGroup, $script:OrdinalIgnoreCase)
    $inTwinSubscription = $null -ne $twinSubscription -and [string]::Equals($accountMatch.Groups['sub'].Value, $twinSubscription, $script:OrdinalIgnoreCase)
    if (-not $inTwinGroup -or -not $inTwinSubscription) { return (& $fail 'target-group' 'The option targetStorageAccountId is not in the twin resource group.') }
    $secretUri = Get-MarsText -Value (Get-MarsMember -InputObject $Options -Name 'passphraseSecretUri')
    if ($null -ne $secretUri -and -not $script:SecretUriPattern.IsMatch($secretUri)) { return (& $fail 'customer-config' 'The option passphraseSecretUri is not a Key Vault secret URI.') }
    $point = Get-MarsMember -InputObject $Options -Name 'recoveryPoint'
    $at = Get-MarsText -Value (Get-MarsMember -InputObject $point -Name 'at')

    [pscustomobject][ordered]@{
        Ok                  = $true
        SourceVaultId       = $vaultId
        HostKind            = $kind
        HostResourceId      = $hostId
        HostPrincipalId     = $principal
        Item                = [string[]]@($itemList)
        TargetAccountId     = $accountId
        TargetAccountGroup  = $accountMatch.Groups['group'].Value
        TargetAccountSub    = $accountMatch.Groups['sub'].Value
        TargetAccountName   = $accountMatch.Groups['name'].Value
        PassphraseSecretUri = $secretUri
        VaultFilePath       = Get-MarsText -Value (Get-MarsMember -InputObject $Options -Name 'vaultCredentialPath')
        HostResultPath      = Get-MarsText -Value (Get-MarsMember -InputObject $Options -Name 'hostResultPath')
        SourceMachine       = Get-MarsText -Value (Get-MarsMember -InputObject $Options -Name 'sourceMachine')
        RecoveryPointAt     = $(if ($null -eq $at) { 'latest' } else { $at })
    }
}

function Get-MarsRecoveryPoint {
    <#
    .SYNOPSIS
        The recovery point to restore: { Ok, RecoveryPoint } with { id, createdAt, tier vault, consistency unknown, source }, or { Ok false, Reason, Detail }.

    .DESCRIPTION
        latest, or the newest point that is not after the requested time. None gives unavailable(retention) and the detail names the earliest point. The vault is read with GET only.
        Consistency remains unknown unless the vault response says otherwise; the members properties.friendlyName and properties.recoveryPointTime are not guessed.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SourceVaultId,
        [AllowNull()][AllowEmptyString()][string]$SourceMachine,
        [AllowNull()][AllowEmptyString()][string]$At = 'latest'
    )

    $version = Get-ConnectApiVersion -Service 'recoveryservicesbackup'
    $items = Invoke-ScanAzRest -Context $Context -Uri ('{0}/backupProtectedItems?api-version={1}' -f $SourceVaultId, $version) -UriParameter @{ '$filter' = "backupManagementType eq 'MAB'" }
    $candidates = @(Get-MarsList -InputObject $items -Name 'value' | Where-Object { $null -ne $_ })
    if (-not [string]::IsNullOrEmpty($SourceMachine)) {
        $candidates = @($candidates | Where-Object {
                $friendly = [string](Get-MarsMember -InputObject (Get-MarsMember -InputObject $_ -Name 'properties') -Name 'friendlyName')
                [string]::Equals($friendly, $SourceMachine, $script:OrdinalIgnoreCase) -or $friendly.StartsWith($SourceMachine + '.', $script:OrdinalIgnoreCase)
            })
    }
    if ($candidates.Count -ne 1) { return [pscustomobject][ordered]@{ Ok = $false; Reason = 'customer-config'; Detail = 'Name the option sourceMachine: the vault holds no single protected item for it.'; RecoveryPoint = $null } }
    $itemId = Get-MarsText -Value (Get-MarsMember -InputObject $candidates[0] -Name 'id')
    $points = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints?api-version={1}' -f $itemId, $version)
    $dated = [System.Collections.Generic.List[object]]::new()
    foreach ($point in @(Get-MarsList -InputObject $points -Name 'value' | Where-Object { $null -ne $_ })) {
        $time = ConvertTo-MarsUtcText -Value (Get-MarsMember -InputObject (Get-MarsMember -InputObject $point -Name 'properties') -Name 'recoveryPointTime')
        $pointId = Get-MarsText -Value (Get-MarsMember -InputObject $point -Name 'id')
        if ($null -ne $time -and $null -ne $pointId) { $dated.Add([pscustomobject]@{ Id = $pointId; At = $time }) }
    }
    $sorted = @($dated | Sort-Object -Property At)
    if ($sorted.Count -eq 0) { return [pscustomobject][ordered]@{ Ok = $false; Reason = 'retention'; Detail = 'The vault holds no recovery point of the protected item.'; RecoveryPoint = $null } }
    $chosen = $sorted[$sorted.Count - 1]
    if (-not [string]::Equals($At, 'latest', $script:Ordinal)) {
        $limit = ConvertTo-MarsUtcText -Value $At
        if ($null -eq $limit) { return [pscustomobject][ordered]@{ Ok = $false; Reason = 'customer-config'; Detail = 'The option recoveryPoint.at is neither latest nor a time.'; RecoveryPoint = $null } }
        $eligible = @($sorted | Where-Object { [string]::CompareOrdinal($_.At, $limit) -le 0 })
        if ($eligible.Count -eq 0) { return [pscustomobject][ordered]@{ Ok = $false; Reason = 'retention'; Detail = ('No recovery point is as old as the requested time; the earliest point is {0}.' -f $sorted[0].At); RecoveryPoint = $null } }
        $chosen = $eligible[$eligible.Count - 1]
    }
    [pscustomobject][ordered]@{
        Ok            = $true
        Reason        = ''
        Detail        = ''
        RecoveryPoint = [pscustomobject][ordered]@{ id = $chosen.Id; createdAt = $chosen.At; tier = 'vault'; consistency = 'unknown'; source = 'azure-backup' }
    }
}

function ConvertTo-MarsHostCommandLine {
    <#
    .SYNOPSIS
        The one line that the Run Command action runs on the host: the host script in one mode with validated arguments. Every value is quoted with single quotes in which every single-quote
        mark of the value is doubled (the apostrophe and the typographic U+2018, U+2019, U+201A and U+201B, which PowerShell reads as quotes too); the run id, the account and the container
        names and the secret URI are checked first, a value that holds CR, LF or NUL (a named value or any entry of the items) is refused with ConnectConfigError, and a credential is never
        an argument (only the path of a file). This is the one place that quotes a value for a host command line.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Check', 'Restore', 'Cleanup')][string]$Mode, [Parameter(Mandatory)][hashtable]$Argument)

    $quote = { param([string]$Text) "'" + $script:SingleQuoteMark.Replace($Text, '$0$0') + "'" }
    # The same refusal for a named value and for every item.
    $refuse = { param([string]$Text) if ($script:LineBreakMark.IsMatch($Text)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'An argument of the host script holds a line break.') } }
    $runId = [string]$Argument['RunId']
    if (-not $script:RunIdPattern.IsMatch($runId)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The run id is not the shape of a drill run id.') }
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add('&')
    $parts.Add((& $quote $script:HostScriptPath))
    $parts.Add('-Mode')
    $parts.Add($Mode)
    $parts.Add('-RunId')
    $parts.Add((& $quote $runId))
    foreach ($name in @('RecoveryPointTime', 'SourceMachine', 'StorageAccountName', 'ContainerName', 'SecretUri', 'VaultFilePath')) {
        $value = $Argument[$name]
        if ($value -is [string] -and $value.Length -gt 0) {
            & $refuse $value
            $parts.Add('-' + $name)
            $parts.Add((& $quote $value))
        }
    }
    $items = @($Argument['Item'] | Where-Object { $_ -is [string] -and $_.Length -gt 0 })
    foreach ($item in $items) { & $refuse $item }
    if ($items.Count -gt 0) { $parts.Add('-Item'); $parts.Add((($items | ForEach-Object { & $quote $_ }) -join ',')) }
    if ($Argument['UseManagedIdentity'] -eq $true) { $parts.Add('-UseManagedIdentity') }
    $parts -join ' '
}

function ConvertTo-MarsHostResult {
    <#
    .SYNOPSIS
        The host result of MarsHostRestore.ps1 as a bounded object with only the members that this provider reads. Anything else is dropped, and a value of the wrong kind raises
        MarsHostResultInvalid, so nothing unknown from a host (or from the file that an operator carries) flows into a result.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Raw)

    $isObject = $null -ne $Raw -and $Raw -isnot [string] -and ($Raw -is [System.Collections.IDictionary] -or $Raw -isnot [System.Collections.IEnumerable])
    if (-not $isObject) { throw (Get-ConnectErrorRecord -Id 'MarsHostResultInvalid' -Message 'The host result is not an object.') }
    $text = { param([string]$Name, [int]$Max) $value = Get-MarsMember -InputObject $Raw -Name $Name; if ($value -is [string] -and $value.Length -gt 0) { ConvertTo-ConnectBoundedText -Text $value -MaxChars $Max } else { $null } }
    $mode = & $text 'mode' 16
    $state = & $text 'state' 16
    $reason = & $text 'reason' 64
    if ($null -eq $state -or $script:HostState -cnotcontains $state) { throw (Get-ConnectErrorRecord -Id 'MarsHostResultInvalid' -Message 'The host result holds no state that this provider knows.') }
    if ($null -ne $reason -and -not $script:ReasonToken.IsMatch($reason)) { throw (Get-ConnectErrorRecord -Id 'MarsHostResultInvalid' -Message 'The host result holds a reason that is not a token.') }
    $whole = { param([string]$Name) $value = Get-MarsMember -InputObject $Raw -Name $Name; if (($value -is [int] -or $value -is [long]) -and $value -ge 0) { [long]$value } else { $null } }
    $flag = { param([string]$Name) $value = Get-MarsMember -InputObject $Raw -Name $Name; if ($value -is [bool]) { $value } else { $null } }
    $time = { param([string]$Name) ConvertTo-MarsUtcText -Value (Get-MarsMember -InputObject $Raw -Name $Name) }
    [pscustomobject][ordered]@{
        mode              = $mode
        state             = $state
        reason            = $(if ($null -eq $reason) { '' } else { $reason })
        recoveryPointTime = & $time 'recoveryPointTime'
        jobStartedAt      = & $time 'jobStartedAt'
        jobCompletedAt    = & $time 'jobCompletedAt'
        uploadCompletedAt = & $time 'uploadCompletedAt'
        fileCount         = & $whole 'fileCount'
        bytes             = & $whole 'bytes'
        stagingPath       = & $text 'stagingPath' 300
        stagingRemoved    = & $flag 'stagingRemoved'
        stagingRemaining  = & $whole 'stagingRemaining'
        windows           = & $flag 'windows'
        serverCore        = & $flag 'serverCore'
        agentPresent      = & $flag 'agentPresent'
        credentialSource  = & $text 'credentialSource' 16
    }
}

function Read-MarsHostOutput {
    <#
    .SYNOPSIS
        The host result out of the answer of the Run Command action: the last JSON object of the standard output, bounded and clean for Test-ConnectSecretFree.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Answer)

    $messages = @(Get-MarsList -InputObject $Answer -Name 'value' | Where-Object { $null -ne $_ } | ForEach-Object { [string](Get-MarsMember -InputObject $_ -Name 'message') })
    $text = ($messages -join "`n")
    $line = @(($text -split "`r?`n") | Where-Object { $_.TrimStart().StartsWith('{', $script:Ordinal) } | Select-Object -Last 1)
    if ($line.Count -eq 0 -or $line[0].Length -gt $script:MaxHostResultBytes) { throw (Get-ConnectErrorRecord -Id 'MarsHostResultInvalid' -Message 'The host answered with no result that can be read.') }
    try { $result = $line[0] | ConvertFrom-Json }
    catch { throw (Get-ConnectErrorRecord -Id 'MarsHostResultInvalid' -Message 'The host answered with a result that is not JSON.') }
    if (-not (Test-ConnectSecretFree -InputObject $result).clean) { throw (Get-ConnectErrorRecord -Id 'MarsHostResultInvalid' -Message 'The host result is not clean and was dropped.') }
    ConvertTo-MarsHostResult -Raw $result
}

function Read-MarsHostResultFile {
    <#
    .SYNOPSIS
        The host result that an operator carries back in a file (options.hostResultPath): a bounded JSON file that passes Test-ConnectSecretFree.

    .DESCRIPTION
        The path is fully qualified on the machine that runs the engine (a drive or UNC path on Windows, a rooted path elsewhere: it names a file that the engine reads, not a path on the
        restore host), names a file (not a link), and the file is at most 8 KB of UTF-8. A file that is missing, too large, not JSON or not clean raises MarsHostResultInvalid
        with fixed text: the message never holds the path or the content.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)

    $invalid = { param([string]$Message) throw (Get-ConnectErrorRecord -Id 'MarsHostResultInvalid' -Message $Message) }
    if (-not [System.IO.Path]::IsPathFullyQualified($Path) -or $Path.Contains('..')) { & $invalid 'The host result path is not an absolute path.' }
    $info = [System.IO.FileInfo]::new($Path)
    if (-not $info.Exists -or $info.Attributes.HasFlag([System.IO.FileAttributes]::ReparsePoint)) { & $invalid 'The host result file does not exist or is a link.' }
    if ($info.Length -gt $script:MaxHostResultBytes) { & $invalid 'The host result file is larger than the limit.' }
    try { $raw = [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false, $true)) | ConvertFrom-Json }
    catch { & $invalid 'The host result file is not UTF-8 JSON.' }
    if (-not (Test-ConnectSecretFree -InputObject $raw).clean) { & $invalid 'The host result file is not clean and was dropped.' }
    ConvertTo-MarsHostResult -Raw $raw
}

function Invoke-ConnectHostScript {
    <#
    .SYNOPSIS
        The host transport: one non-persistent Run Command action toward the restore host (azure-vm), or nothing (operator). Returns the host result, or $null for an operator host.

    .DESCRIPTION
        The action is the one write family of this provider besides the container PUT: a POST to <host resource id>/runCommand, sent only after Assert-NotProtectedResource and never
        toward a protected id. The request carries the command line of ConvertTo-MarsHostCommandLine (a path for a credential file, never its content). unverified: the polling of a
        long-running Run Command (the Learn page names no protocol): an answer with no value raises MarsHostResultInvalid.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][ValidateSet('azure-vm', 'operator')][string]$HostKind,
        [Parameter(Mandatory)][string]$HostResourceId,
        [Parameter(Mandatory)][ValidateSet('Check', 'Restore', 'Cleanup')][string]$Mode,
        [Parameter(Mandatory)][hashtable]$Argument,
        [AllowEmptyCollection()][string[]]$ProtectedId = @()
    )

    if ($HostKind -ceq 'operator') { return $null }
    $uri = '{0}/runCommand' -f $HostResourceId
    Assert-NotProtectedResource -ResourceId $uri -ProtectedId $ProtectedId -Method 'POST'
    $body = [ordered]@{ commandId = 'RunPowerShellScript'; script = [string[]]@((ConvertTo-MarsHostCommandLine -Mode $Mode -Argument $Argument)) }
    $answer = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $uri, (Get-ConnectApiVersion -Service compute)) -Method POST -Body $body
    Read-MarsHostOutput -Answer $answer
}

function Get-MarsHostVm {
    <#
    .SYNOPSIS
        The facts of an Azure virtual machine that is a restore host, from one GET with the instance view: { OsType, Running, OsName }. A read that fails is raised.

    .DESCRIPTION
        unverified: the members properties.storageProfile.osDisk.osType, properties.instanceView.statuses[].code and properties.instanceView.osName (Learn lists the view and its
        PowerState codes; the members of the operating system name are not in a read of this repository).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$HostResourceId
    )

    if (-not $script:VmIdPattern.IsMatch($HostResourceId)) { throw (Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'The restore host is not the resource id of a virtual machine.') }
    $vm = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $HostResourceId, (Get-ConnectApiVersion -Service compute)) -UriParameter @{ '$expand' = 'instanceView' }
    $properties = Get-MarsMember -InputObject $vm -Name 'properties'
    $view = Get-MarsMember -InputObject $properties -Name 'instanceView'
    [pscustomobject][ordered]@{
        OsType  = Get-MarsText -Value (Get-MarsMember -InputObject (Get-MarsMember -InputObject (Get-MarsMember -InputObject $properties -Name 'storageProfile') -Name 'osDisk') -Name 'osType')
        Running = @(Get-MarsList -InputObject $view -Name 'statuses' | ForEach-Object { [string](Get-MarsMember -InputObject $_ -Name 'code') }) -ccontains 'PowerState/running'
        OsName  = Get-MarsText -Value (Get-MarsMember -InputObject $view -Name 'osName')
    }
}

function Test-MarsRestorePrerequisite {
    <#
    .SYNOPSIS
        The pre-flight of a restore: { checks[{ id, state, reason }] } with state pass or unavailable, in this order: the common restore ids (target-group, key-access, role, region,
        private-endpoint, private-dns), then restore-host, mars-registration, credential-unavailable, passphrase and cmk-vault. It creates nothing.
        In a real preflight, the azure-vm host action runs the host-side Check mode through Run Command; a plan preflight is marked as
        Context.PreflightMode = plan, and the Azure wrapper refuses that non-read action before az starts.

    .DESCRIPTION
        The id of a check is the id of the descriptor prerequisite that becomes the coverage reason (Invoke-RestoreProvider and ConvertTo-RestoreModuleResult use the id of the
        first unavailable check), so the credential check carries the id credential-unavailable. A check that does not apply (the credential of a same-machine recovery, the
        passphrase of an operator host, where the operator types it) is a pass whose reason is not-applicable, because the restore-provider check has no other state. The inputs
        that the six common checks take (the members of their entries), the encryption member of the vault that marks a customer key, the members of the protection container
        and of the virtual machine view are validated or read before the result is formed.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Source,
        [string[]]$ProtectedId = @()
    )

    $checks = [System.Collections.Generic.List[pscustomobject]]::new()
    $add = { param([string]$Id, [bool]$Pass, [string]$Reason) $checks.Add((New-ConnectCheck -Id $Id -State $(if ($Pass) { 'pass' } else { 'unavailable' }) -Reason $Reason)) }
    $isVm = $Source.HostKind -ceq 'azure-vm'
    $vmName = $(if ($isVm) { $script:VmIdPattern.Match($Source.HostResourceId).Groups['name'].Value } else { '' })

    # The passphrase secret is read once, through the versions listing (metadata only, no value), and decides both key-access and passphrase. $null: nothing to read.
    $secretUsable = $null
    if ($isVm) {
        $secretUsable = $false
        if (-not [string]::IsNullOrEmpty($Source.PassphraseSecretUri)) {
            try {
                $versions = Invoke-ScanAzRest -Context $Context -Uri ('{0}/versions?api-version={1}' -f $Source.PassphraseSecretUri, (Get-ConnectApiVersion -Service keyvaultdata)) -Resource $script:KeyVaultResource
                $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                $secretUsable = @(Get-MarsList -InputObject $versions -Name 'value' | Where-Object {
                        $attributes = Get-MarsMember -InputObject $_ -Name 'attributes'
                        $expires = Get-MarsMember -InputObject $attributes -Name 'exp'
                        (Get-MarsMember -InputObject $attributes -Name 'enabled') -eq $true -and ($null -eq $expires -or $expires -gt $now)
                    }).Count -gt 0
            }
            catch { $secretUsable = $false }
        }
    }
    $requirement = [System.Collections.Generic.List[hashtable]]::new()
    $requirement.Add(@{ Scope = $Source.TargetAccountId; Action = [string[]]@('Microsoft.Storage/storageAccounts/blobServices/containers/write') })
    if ($isVm) { $requirement.Add(@{ Scope = $Source.TargetAccountId; Action = [string[]]@('Microsoft.Authorization/roleAssignments/write') }) }
    $entries = @(
        @{ Id = 'target-group'; ResourceGroup = $Source.TargetAccountGroup; VaultId = $Source.SourceVaultId }
        @{ Id = 'key-access'; Proof = ($secretUsable -ne $false) }
        @{ Id = 'role'; Requirement = $requirement.ToArray() }
        @{ Id = 'region'; VaultId = $Source.SourceVaultId }
        @{ Id = 'private-endpoint'; VaultId = $Source.SourceVaultId }
        @{ Id = 'private-dns'; VaultId = $Source.SourceVaultId }
    )
    try {
        foreach ($row in @((Test-RestorePreflight -Context $Context -Checks $entries).checks)) { & $add ([string]$row.id) ([string]$row.state -ceq 'pass') ([string]$row.reason) }
    }
    catch { & $add 'target-group' $false 'check-error' }

    $factResult = $null
    $hostReason = ''
    if ($isVm) {
        try {
            $hostVm = Get-MarsHostVm -Context $Context -HostResourceId $Source.HostResourceId
            if ($hostVm.OsType -cne 'Windows' -or -not $hostVm.Running) { $hostReason = 'restore-host' }
            else {
                $factResult = Invoke-ConnectHostScript -Context $Context -HostKind 'azure-vm' -HostResourceId $Source.HostResourceId -Mode 'Check' -Argument @{ RunId = $Context.RunId; VaultFilePath = $Source.VaultFilePath } -ProtectedId $ProtectedId
                if ($null -eq $factResult -or $factResult.windows -ne $true -or $factResult.serverCore -eq $true -or $factResult.agentPresent -ne $true) { $hostReason = 'restore-host' }
            }
        }
        catch { $hostReason = 'restore-host' }
    }
    & $add 'restore-host' ($hostReason.Length -eq 0) $(if ($hostReason.Length -gt 0) { $hostReason } elseif ($isVm) { '' } else { 'not-applicable' })

    $registered = $true
    $registration = 'not-applicable'
    if ($isVm) {
        try {
            $containers = Invoke-ScanAzRest -Context $Context -Uri ('{0}/backupProtectionContainers?api-version={1}' -f $Source.SourceVaultId, (Get-ConnectApiVersion -Service 'recoveryservicesbackup')) -UriParameter @{ '$filter' = "backupManagementType eq 'MAB'" }
            $registered = @(Get-MarsList -InputObject $containers -Name 'value' | Where-Object {
                    $friendly = [string](Get-MarsMember -InputObject (Get-MarsMember -InputObject $_ -Name 'properties') -Name 'friendlyName')
                    [string]::Equals($friendly, $vmName, $script:OrdinalIgnoreCase) -or $friendly.StartsWith($vmName + '.', $script:OrdinalIgnoreCase)
                }).Count -gt 0
        }
        catch { $registered = $false }
        $registration = $(if ($registered) { '' } else { 'not-registered' })
    }
    & $add 'mars-registration' $registered $registration

    $alternate = $isVm -and -not [string]::IsNullOrEmpty($Source.SourceMachine) -and -not [string]::Equals($Source.SourceMachine, $vmName, $script:OrdinalIgnoreCase)
    if (-not $alternate) { & $add 'credential-unavailable' $true 'not-applicable' }
    else {
        $credentialUsable = $null -ne $factResult -and $factResult.credentialSource -ceq 'file'
        & $add 'credential-unavailable' $credentialUsable $(if ($credentialUsable) { '' } else { 'credential-unavailable' })
    }

    if (-not $isVm) { & $add 'passphrase' $true 'not-applicable' }
    else { & $add 'passphrase' $secretUsable $(if ($secretUsable) { '' } else { 'passphrase-unavailable' }) }

    try {
        $vault = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $Source.SourceVaultId, (Get-ConnectApiVersion -Service 'recoveryservices'))
        $encryption = Get-MarsMember -InputObject (Get-MarsMember -InputObject $vault -Name 'properties') -Name 'encryption'
        $keyUri = Get-MarsText -Value (Get-MarsMember -InputObject (Get-MarsMember -InputObject $encryption -Name 'keyVaultProperties') -Name 'keyUri')
        & $add 'cmk-vault' ($null -eq $keyUri) $(if ($null -eq $keyUri) { '' } else { 'cmk-vault' })
    }
    catch { & $add 'cmk-vault' $false 'cmk-vault' }
    [pscustomobject]@{ checks = $checks.ToArray() }
}

function New-MarsHostStagingReport {
    <#
    .SYNOPSIS
        The report of the staging folder on the restore host { host, path, runId, removal }: bounded text that is clean for Test-ConnectSecretFree. The folder is no cleanup ref:
        the host script removes it, or the operator does.

    .PARAMETER StagingPath
        The path that the host result names; the default is the default staging root joined with the run id.

    .PARAMETER Removed
        $true when the host result confirms that the folder is gone: the removal text then says so.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$HostResourceId,
        [Parameter(Mandatory)][string]$RunId,
        [AllowNull()][AllowEmptyString()][string]$StagingPath,
        [switch]$Removed
    )

    $path = $(if ([string]::IsNullOrEmpty($StagingPath)) { $script:DefaultStagingRoot + '\' + $RunId } else { $StagingPath })
    $removal = $(if ($Removed) { 'The host script already removed the folder.' } else { ('Run on that host: MarsHostRestore.ps1 -Mode Cleanup -RunId {0}' -f $RunId) })
    $report = [pscustomobject][ordered]@{
        host    = (ConvertTo-ConnectBoundedText -Text $HostResourceId -MaxChars 300)
        path    = (ConvertTo-ConnectBoundedText -Text $path -MaxChars 300)
        runId   = (ConvertTo-ConnectBoundedText -Text $RunId -MaxChars 60)
        removal = (ConvertTo-ConnectBoundedText -Text $removal -MaxChars 300)
    }
    $report
}

function New-MarsRestoreResult {
    <#
    .SYNOPSIS
        The restore-provider result of one call: provider, recovery point, timings, restored refs, cleanup refs, the findings, the pre-flight and the cost.

    .DESCRIPTION
        The timing members come from the host result (the MARS job times and the end of the upload) and are left null when the host did not give them: an unknown time is never
        guessed. The canonical measurements are not listed here: ConvertTo-RestoreModuleResult derives restore.job.started, restore.job.completed, restore.data.ready,
        restore.job.duration, restore.recoverypoint.created and restore.recoverypoint.age from these members and from the recovery point (source platform for the MARS job times,
        forge-timer for restore.data.ready), so listing them again in measurements[] would count each twice. A call that did not complete carries failure { reason, detail }
        and no restored ref.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$RecoveryPoint,
        [Parameter(Mandatory)][AllowNull()][object]$RestoredRef,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$CleanupRef,
        [AllowEmptyCollection()][object[]]$Check = @(),
        [AllowNull()][object]$HostResult,
        [AllowNull()][AllowEmptyString()][string]$RequestedAt,
        [AllowEmptyCollection()][object[]]$Finding = @(),
        [AllowNull()][object]$Failure,
        [ValidatePattern('^[a-z0-9][a-z0-9-]{0,63}\z', Options = 'None')][string]$ProviderId = $script:ProviderId
    )

    $result = [ordered]@{
        provider       = [pscustomobject][ordered]@{ id = $ProviderId; version = $script:ProviderVersion; kind = 'native' }
        recoveryPoint  = $RecoveryPoint
        requestedAt    = $(if ([string]::IsNullOrEmpty($RequestedAt)) { $null } else { $RequestedAt })
        jobStartedAt   = ConvertTo-MarsUtcText -Value (Get-MarsMember -InputObject $HostResult -Name 'jobStartedAt')
        jobCompletedAt = ConvertTo-MarsUtcText -Value (Get-MarsMember -InputObject $HostResult -Name 'jobCompletedAt')
        dataReadyAt    = ConvertTo-MarsUtcText -Value (Get-MarsMember -InputObject $HostResult -Name 'uploadCompletedAt')
        restoredRefs   = [object[]]@(@($RestoredRef) | Where-Object { $null -ne $_ })
        cleanupRefs    = [object[]]@($CleanupRef | Where-Object { $null -ne $_ })
    }
    if ($null -ne $Failure) { $result['failure'] = $Failure }
    $result['measurements'] = [object[]]@()
    $result['findings'] = [object[]]@($Finding | Where-Object { $null -ne $_ })
    $result['preflight'] = [pscustomobject]@{ checks = [object[]]@($Check | Where-Object { $null -ne $_ }) }
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

function Get-MarsStagingContainer {
    <#
    .SYNOPSIS
        The staging container as the storage service reports it (one GET), or $null when the service says that the container, the account or the group is not there.

    .DESCRIPTION
        The absent state is read only from a ScanAzRestFailed whose service code is ContainerNotFound, StorageAccountNotFound, ResourceGroupNotFound or ResourceNotFound, never from
        the status alone (the same rule as the cleanup handler); any other failure is raised unchanged.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ContainerId
    )

    try { Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $ContainerId, (Get-ConnectApiVersion -Service 'storage')) }
    catch {
        $failure = $_.Exception
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanAzRestFailed', $script:Ordinal) -and $script:AbsentCode -ccontains [string]$failure.ServiceErrorCode) { return $null }
        throw
    }
}

function Get-MarsRoleDefinitionId {
    <#
    .SYNOPSIS
        The id of a built-in role by its name (one GET of the role definitions of the subscription), or $null when the name does not name exactly one. No role id is typed in this code.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Name
    )

    if (-not $script:RoleNamePattern.IsMatch($Name) -or -not $script:GuidPattern.IsMatch($SubscriptionId)) { return $null }
    $uri = '/subscriptions/{0}/providers/Microsoft.Authorization/roleDefinitions?api-version={1}' -f $SubscriptionId, (Get-ConnectApiVersion -Service 'authorization')
    $answer = Invoke-ScanAzRest -Context $Context -Uri $uri -UriParameter @{ '$filter' = "roleName eq '$Name'" }
    $rows = @(Get-MarsList -InputObject $answer -Name 'value' | Where-Object { $null -ne $_ })
    if ($rows.Count -ne 1) { return $null }
    Get-MarsText -Value (Get-MarsMember -InputObject $rows[0] -Name 'id')
}

function Get-MarsSecretScope {
    <#
    .SYNOPSIS
        The scope of the passphrase secret for a role assignment, <key vault id>/secrets/<name>, found by one Resource Graph read of the vault name of the secret URI; $null when the
        URI is not a secret URI or the name does not name exactly one vault.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SecretUri
    )

    $match = $script:SecretUriPattern.Match($SecretUri)
    if (-not $match.Success) { return $null }
    $found = Invoke-ScanAzGraph -Context $Context -Query ("resources | where type =~ 'microsoft.keyvault/vaults' | where name =~ '{0}' | project id" -f $match.Groups['vault'].Value)
    $rows = @($found.Rows)
    if ($found.Truncated -or $rows.Count -ne 1) { return $null }
    $vaultId = Get-MarsText -Value (Get-MarsMember -InputObject $rows[0] -Name 'id')
    if ($null -eq $vaultId) { return $null }
    '{0}/secrets/{1}' -f $vaultId, $match.Groups['name'].Value
}

Export-ModuleMember -Function Resolve-MarsRestoreSource, Test-MarsRestorePrerequisite, Get-MarsRecoveryPoint, Invoke-ConnectHostScript, New-MarsHostStagingReport, New-MarsRestoreResult, Get-MarsDefaultStagingRoot, New-MarsFinding, Get-MarsStagingContainer, Get-MarsRoleDefinitionId, Get-MarsSecretScope, Read-MarsHostResultFile, ConvertTo-MarsHostCommandLine, Get-MarsHostVm
