#Requires -Version 7.4

# RestoreWarmShell.psm1: the warm shell with a disk swap.
#
#   Find-WarmShell        looks in the twin group for a pre-staged VM that the restored disks can be swapped into (a VM that carries the tag that names the
#                         role warm-shell, or the one that the caller names), checks it against the rules and says which rule fails.
#   Invoke-WarmShellSwap  deallocates the shell, swaps its OS disk for the restored one, attaches the restored data disks, starts it and waits until it runs
#                         the restored disk, and measures the time. A failed swap puts the original disks back.
#
# What this is and is not. The swap approximates live mount: the restored disks are put under a VM that already exists, and the time that it takes is measured.
# Nothing here is zero-copy or instant, and no text of this module says so. The same-size rule is this module's own design, not specification text.
#
# The rules, each named when it fails, so that a caller can read why a shell was refused: region, zone, os-type, hyperv-generation, os-disk-size
# (exactly the size of the restored OS disk, never at least), storage-type (the VM size supports the storage type of the restored disk: a premium disk needs the
# capability PremiumIO, an ultra or premium v2 disk the capability UltraSSDAvailable, any other disk none) and encryption (the same encryption type and the same
# disk encryption set; a disk under Azure Disk Encryption or a confidential disk is never swapped). Around them: twin-scope (the choke point would refuse a write to
# the VM, which Test-TwinResourceRequest says without sending anything), shell-os-disk (the shell has no managed OS disk that can be read), not-found (the VM that
# the caller named is not there) and no-candidate (no VM carries the tag). Every fact that cannot be read fails closed with its rule.
#
# Every call goes through Invoke-TwinResourceRest: reads anywhere, and the writes (deallocate, the PATCH of the storage profile, start) only inside the twin group, so
# a shell outside it is refused by the door and never by a check of this module. This module writes no tag: the tag that names the role is only ever read.
# Reading a list (the VMs of the twin group, the compute SKUs) goes through Get-RestPagedItem of AzureBackupRest, with the page limit that each list needs.
#
# The door judges the path of a write and cannot see a disk id in the body of one: the PATCH of the storage profile names the disks, and a disk of another group would be attached under the shell and
# booted. So a restored disk is judged by this module before it is read, and before any write: it has to be a disk that the door would let a PATCH through to (the twin group of the context, never the
# source group or another group or subscription: Test-TwinResourceRequest, nothing is sent), and the disk that is read has to be held by no machine (managedBy). Anything else is an ArgumentException for
# RestoredDisk. Find-WarmShell judges its disk the same way, through the same function (Read-WarmShellRestoredDisk).

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AzureBackupRest.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

$script:Invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:InvariantIgnoreCase = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
$script:GuidPattern = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
$script:MaxCandidates = 20
$script:MaxVmPages = 5
$script:MaxSkuPages = 20
$script:RevertSeconds = 300
$script:RefusedErrorId = [System.Collections.Generic.HashSet[string]]::new([string[]]@('AzureBackupWriteRefused', 'TwinWriteRefused', 'ScanDeadlineExceeded'), [System.StringComparer]::Ordinal)

# The capability of a VM size that a storage type of a disk needs. A type that is not here is not known and fails closed.
$script:StorageCapability = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:StorageCapability['Standard_LRS'] = ''
$script:StorageCapability['StandardSSD_LRS'] = ''
$script:StorageCapability['StandardSSD_ZRS'] = ''
$script:StorageCapability['Premium_LRS'] = 'PremiumIO'
$script:StorageCapability['Premium_ZRS'] = 'PremiumIO'
$script:StorageCapability['UltraSSD_LRS'] = 'UltraSSDAvailable'
$script:StorageCapability['PremiumV2_LRS'] = 'UltraSSDAvailable'

$script:DefaultEncryptionType = 'EncryptionAtRestWithPlatformKey'

# ---- small readers ----

function Get-WarmShellMember {
    <#
    .SYNOPSIS
        One member of an object or a dictionary, or $null when it is not there; never an error, whatever the shape of the input.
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

function Get-WarmShellText {
    <#
    .SYNOPSIS
        A member that is a text, or $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $value = Get-WarmShellMember -InputObject $InputObject -Name $Name
    if ($value -is [string]) { return $value }
    $null
}

function Get-WarmShellTextList {
    <#
    .SYNOPSIS
        The texts of a list member, in the order given; anything else is an empty list.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    $list = [System.Collections.Generic.List[string]]::new()
    if ($Value -is [System.Collections.IList]) { foreach ($one in $Value) { if ($one -is [string]) { $list.Add($one) } } }
    , $list.ToArray()
}

function Get-WarmShellWholeNumber {
    <#
    .SYNOPSIS
        A number that is a whole number as a [long], or $null: a size that is missing, a text or a fraction is not a size.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [int] -or $Value -is [long] -or $Value -is [uint32]) { return [long]$Value }
    if ($Value -is [double] -and -not [double]::IsNaN($Value) -and -not [double]::IsInfinity($Value) -and [math]::Floor($Value) -eq $Value -and [math]::Abs($Value) -lt 9e15) { return [long]$Value }
    $null
}

function Test-WarmShellSameText {
    <#
    .SYNOPSIS
        Whether two values are both texts that are not empty and equal, ordinally and ignoring letter case, as Azure reads names and ids.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right)

    if ($Left -isnot [string] -or $Right -isnot [string] -or $Left.Length -eq 0 -or $Right.Length -eq 0) { return $false }
    [string]::Equals($Left, $Right, [System.StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-WarmShellLocation {
    <#
    .SYNOPSIS
        A location as Azure compares it: without spaces and in lower case (West US is westus), or $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value)) { return $null }
    $Value.Replace(' ', '').ToLowerInvariant()
}

function Get-WarmShellResourceId {
    <#
    .SYNOPSIS
        The id of a disk or of a VM from a text or from an object or a dictionary that holds it as id (any letter case): the id has the shape of a resource of
        that type or it is an ArgumentException that names the parameter, before any call.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][ValidateSet('disks', 'virtualMachines', IgnoreCase = $false)][string]$Type,
        [Parameter(Mandatory)][string]$Name
    )

    $id = $null
    if ($Value -is [string]) { $id = $Value }
    elseif ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in @('id', 'Id')) { if ($null -eq $id -and $Value.Contains($key)) { $id = $Value[$key] } }
    }
    elseif ($null -ne $Value) {
        $property = $Value.PSObject.Properties['id']
        if ($null -ne $property) { $id = $property.Value }
    }
    $pattern = "\A/subscriptions/$script:GuidPattern/resourceGroups/[A-Za-z0-9._-]{1,90}/providers/Microsoft\.Compute/$Type/[A-Za-z0-9._-]{1,80}\z"
    if ($id -isnot [string] -or -not [regex]::IsMatch($id, $pattern, $script:InvariantIgnoreCase)) {
        throw [System.ArgumentException]::new("The value is not the id of a $Type resource (a text, or an object with an id).", $Name)
    }
    $id
}

function Get-WarmShellNow {
    <#
    .SYNOPSIS
        The current UTC time from the clock that was given; a time of unspecified kind is refused.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][scriptblock]$Clock)

    $value = & $Clock
    if ($value -isnot [datetime]) { throw [System.ArgumentException]::new('A time is a date and time.', 'NowScript') }
    if ($value.Kind -eq [System.DateTimeKind]::Unspecified) { throw [System.ArgumentException]::new('A time of unspecified kind could be read an hour off; give a UTC or a local time.', 'NowScript') }
    $value.ToUniversalTime()
}

function Get-WarmShellRound {
    <#
    .SYNOPSIS
        Seconds to the millisecond, half away from zero.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)][double]$Seconds)

    [math]::Round($Seconds, 3, [System.MidpointRounding]::AwayFromZero)
}

function Format-WarmShellDuration {
    <#
    .SYNOPSIS
        Seconds as text with at most three decimals and a dot, whatever the culture.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][double]$Seconds)

    $Seconds.ToString('0.###', [cultureinfo]::InvariantCulture)
}

# ---- facts and rules ----

function Get-WarmShellDiskFact {
    <#
    .SYNOPSIS
        What the rules need of a managed disk, each fact $null (or empty) when the answer does not hold it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Disk)

    $properties = Get-WarmShellMember -InputObject $Disk -Name 'properties'
    $encryption = Get-WarmShellMember -InputObject $properties -Name 'encryption'
    $settings = Get-WarmShellMember -InputObject $properties -Name 'encryptionSettingsCollection'
    $enabled = Get-WarmShellMember -InputObject $settings -Name 'enabled'
    [pscustomobject][ordered]@{
        Id              = Get-WarmShellText -InputObject $Disk -Name 'id'
        Name            = Get-WarmShellText -InputObject $Disk -Name 'name'
        Location        = ConvertTo-WarmShellLocation -Value (Get-WarmShellMember -InputObject $Disk -Name 'location')
        Zones           = (Get-WarmShellTextList -Value (Get-WarmShellMember -InputObject $Disk -Name 'zones'))
        OsType          = Get-WarmShellText -InputObject $properties -Name 'osType'
        Generation      = Get-WarmShellText -InputObject $properties -Name 'hyperVGeneration'
        SizeGb          = Get-WarmShellWholeNumber -Value (Get-WarmShellMember -InputObject $properties -Name 'diskSizeGB')
        StorageType     = Get-WarmShellText -InputObject (Get-WarmShellMember -InputObject $Disk -Name 'sku') -Name 'name'
        EncryptionType  = Get-WarmShellText -InputObject $encryption -Name 'type'
        EncryptionSetId = Get-WarmShellText -InputObject $encryption -Name 'diskEncryptionSetId'
        AdeEnabled      = ($enabled -is [bool] -and $enabled)
        SecurityType    = Get-WarmShellText -InputObject (Get-WarmShellMember -InputObject $properties -Name 'securityProfile') -Name 'securityType'
    }
}

function Read-WarmShellRestoredDisk {
    <#
    .SYNOPSIS
        Reads one restored disk, after it has passed the two checks that every write of this module rests on: it is a disk of the twin group, and no machine holds it.

    .DESCRIPTION
        The id is judged first, as the PATCH of that disk with Test-TwinResourceRequest, which sends nothing: the subscription and the group of the id have to be the twin's (never the source group,
        another group or another subscription), so a disk outside the twin group is never read and never named in a write. The disk that is then read has to have no managedBy: a restored disk is a new
        disk that no machine holds, and a member that is no text is no proof of a free disk (the rule of the cleanup handler of the kind disk). A read that answers nothing is refused too, as that handler refuses it: it rules out no
        machine. Any of the three failures is an ArgumentException for RestoredDisk, and
        its message names the reason of the door and never the id. Both callers read their disks before their first write, so each of the three comes before any write.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$DiskId)

    $scope = Test-TwinResourceRequest -Context $Context -Method 'PATCH' -Path $DiskId
    if (-not $scope.Allowed) { throw [System.ArgumentException]::new("A restored disk has to be a disk of the twin group of the context, and the choke point refuses this one ($($scope.Reason)).", 'RestoredDisk') }
    $disk = Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path $DiskId
    if ($null -eq $disk) { throw [System.ArgumentException]::new('The read of the restored disk answered nothing, so no machine can be ruled out.', 'RestoredDisk') }
    $holder = Get-WarmShellMember -InputObject $disk -Name 'managedBy'
    if ($null -ne $holder -and ($holder -isnot [string] -or $holder.Length -gt 0)) { throw [System.ArgumentException]::new('A restored disk is held by a machine already, so it cannot be swapped under a shell.', 'RestoredDisk') }
    $disk
}

function Test-WarmShellZone {
    <#
    .SYNOPSIS
        Whether two lists of zones hold the same zones: none and none is the same, a zone and none is not.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyCollection()][string[]]$Left, [AllowEmptyCollection()][string[]]$Right)

    $one = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Left), [System.StringComparer]::Ordinal)
    $other = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Right), [System.StringComparer]::Ordinal)
    $one.SetEquals($other)
}

function Get-WarmShellEncryptionKey {
    <#
    .SYNOPSIS
        The encryption of a disk as one text that two disks share when they are encrypted alike, or $null for a disk that is never swapped (Azure Disk Encryption,
        a confidential disk). The type defaults to the platform key, and the disk encryption set is compared ignoring letter case, as Azure compares ids.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Fact)

    if ($Fact.AdeEnabled) { return $null }
    if ($null -ne $Fact.SecurityType -and $Fact.SecurityType.StartsWith('ConfidentialVM', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $type = $(if ([string]::IsNullOrWhiteSpace($Fact.EncryptionType)) { $script:DefaultEncryptionType } else { $Fact.EncryptionType })
    $set = $(if ($null -eq $Fact.EncryptionSetId) { '' } else { $Fact.EncryptionSetId.ToLowerInvariant() })
    "$type|$set"
}

function Test-WarmShellStorageType {
    <#
    .SYNOPSIS
        Whether the VM size of a SKU entry supports a storage type: no capability is needed for a standard disk, PremiumIO for a premium one and UltraSSDAvailable
        for an ultra or premium v2 one, and the capability has to read True. A storage type that is not known, or a size that is not found, is not supported.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][string]$StorageType, [AllowNull()][object]$SkuEntry)

    if ([string]::IsNullOrWhiteSpace($StorageType)) { return $false }
    $needed = $null
    if (-not $script:StorageCapability.TryGetValue($StorageType, [ref]$needed)) { return $false }
    if ($needed.Length -eq 0) { return $true }
    if ($null -eq $SkuEntry) { return $false }
    $capability = Get-WarmShellMember -InputObject $SkuEntry -Name 'capabilities'
    if ($capability -isnot [System.Collections.IList]) { return $false }
    foreach ($entry in $capability) {
        if ([string]::Equals((Get-WarmShellText -InputObject $entry -Name 'name'), $needed, [System.StringComparison]::Ordinal) -and
            [string]::Equals((Get-WarmShellText -InputObject $entry -Name 'value'), 'True', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

function Get-WarmShellFailedRule {
    <#
    .SYNOPSIS
        The names of the rules that a shell fails against the restored OS disk, in a fixed order: region, zone, os-type, hyperv-generation,
        os-disk-size, storage-type and encryption. Each rule is judged alone, so one fault names one rule.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Disk,
        [Parameter(Mandatory)][pscustomobject]$Shell,
        [Parameter(Mandatory)][pscustomobject]$ShellDisk,
        [AllowNull()][object]$SkuEntry
    )

    $failed = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Disk.Location -or $null -eq $Shell.Location -or -not [string]::Equals($Disk.Location, $Shell.Location, [System.StringComparison]::Ordinal)) { $failed.Add('region') }
    if (-not (Test-WarmShellZone -Left $Disk.Zones -Right $Shell.Zones)) { $failed.Add('zone') }
    if (-not (Test-WarmShellSameText -Left $Disk.OsType -Right $ShellDisk.OsType)) { $failed.Add('os-type') }
    if (-not (Test-WarmShellSameText -Left $Disk.Generation -Right $ShellDisk.Generation)) { $failed.Add('hyperv-generation') }
    if ($null -eq $Disk.SizeGb -or $null -eq $ShellDisk.SizeGb -or $Disk.SizeGb -ne $ShellDisk.SizeGb) { $failed.Add('os-disk-size') }
    if (-not (Test-WarmShellStorageType -StorageType $Disk.StorageType -SkuEntry $SkuEntry)) { $failed.Add('storage-type') }
    $diskKey = Get-WarmShellEncryptionKey -Fact $Disk
    $shellKey = Get-WarmShellEncryptionKey -Fact $ShellDisk
    if ($null -eq $diskKey -or $null -eq $shellKey -or -not [string]::Equals($diskKey, $shellKey, [System.StringComparison]::Ordinal)) { $failed.Add('encryption') }
    , $failed.ToArray()
}

function Get-WarmShellSku {
    <#
    .SYNOPSIS
        The entry of the Compute SKU list of the region for a VM size, or $null: the list is read once for the search (-Cache) and only virtualMachines entries count.
        A region that is not letters and digits (it goes into a filter) is not read: the list is empty and no size is found.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Cache,
        [AllowNull()][AllowEmptyString()][string]$Region,
        [AllowNull()][string]$Size
    )

    if (-not $Cache.Loaded) {
        $Cache.Loaded = $true
        if (-not [string]::IsNullOrEmpty($Region) -and [regex]::IsMatch($Region, '\A[a-z0-9]{1,40}\z', $script:Invariant)) {
            $path = "/subscriptions/$($Context.Twin.SubscriptionId)/providers/Microsoft.Compute/skus"
            $Cache.Entry = @((Get-RestPagedItem -Context $Context -Door 'Twin' -Path $path -UriParameter @{ '$filter' = "location eq '$Region'" } -MaxPage $script:MaxSkuPages).Item)
        }
    }
    if ([string]::IsNullOrWhiteSpace($Size)) { return $null }
    foreach ($entry in $Cache.Entry) {
        if ([string]::Equals((Get-WarmShellText -InputObject $entry -Name 'resourceType'), 'virtualMachines', [System.StringComparison]::OrdinalIgnoreCase) -and
            [string]::Equals((Get-WarmShellText -InputObject $entry -Name 'name'), $Size, [System.StringComparison]::OrdinalIgnoreCase)) { return , $entry }
    }
    $null
}

function Test-WarmShellCandidate {
    <#
    .SYNOPSIS
        Judges one VM of the twin group as a shell for the restored OS disk: the rules that fail, by name, and the facts of the shell.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Disk,
        [Parameter(Mandatory)][object]$Vm,
        [Parameter(Mandatory)][pscustomobject]$Cache
    )

    $vmId = Get-WarmShellText -InputObject $Vm -Name 'id'
    $name = Get-WarmShellText -InputObject $Vm -Name 'name'
    $properties = Get-WarmShellMember -InputObject $Vm -Name 'properties'
    $storage = Get-WarmShellMember -InputObject $properties -Name 'storageProfile'
    $osDisk = Get-WarmShellMember -InputObject $storage -Name 'osDisk'
    $managed = Get-WarmShellMember -InputObject $osDisk -Name 'managedDisk'
    $shell = [pscustomobject][ordered]@{
        Id       = $vmId
        Name     = $name
        Location = ConvertTo-WarmShellLocation -Value (Get-WarmShellMember -InputObject $Vm -Name 'location')
        Zones    = (Get-WarmShellTextList -Value (Get-WarmShellMember -InputObject $Vm -Name 'zones'))
        Size     = Get-WarmShellText -InputObject (Get-WarmShellMember -InputObject $properties -Name 'hardwareProfile') -Name 'vmSize'
        OsDiskId = Get-WarmShellText -InputObject $managed -Name 'id'
    }
    $failed = [System.Collections.Generic.List[string]]::new()
    $scope = $null
    if ($vmId -is [string]) { $scope = Test-TwinResourceRequest -Context $Context -Method 'POST' -Path "$vmId/deallocate" }
    if ($null -eq $scope -or -not $scope.Allowed) { $failed.Add('twin-scope') }
    $shellDisk = $null
    if ($shell.OsDiskId -is [string] -and [regex]::IsMatch($shell.OsDiskId, "\A/subscriptions/$script:GuidPattern/resourceGroups/[A-Za-z0-9._-]{1,90}/providers/Microsoft\.Compute/disks/[A-Za-z0-9._-]{1,80}\z", $script:InvariantIgnoreCase)) {
        $shellDisk = Get-WarmShellDiskFact -Disk (Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path $shell.OsDiskId)
    }
    if ($null -eq $shellDisk) { $failed.Add('shell-os-disk') }
    else {
        $sku = Get-WarmShellSku -Context $Context -Cache $Cache -Region $Disk.Location -Size $shell.Size
        foreach ($rule in (Get-WarmShellFailedRule -Disk $Disk -Shell $shell -ShellDisk $shellDisk -SkuEntry $sku)) { $failed.Add($rule) }
    }
    [pscustomobject][ordered]@{ Shell = $shell; FailedRule = [string[]]$failed.ToArray() }
}

function Get-WarmShellOrdinalOrder {
    <#
    .SYNOPSIS
        The items ordered by the text that a script block gives for each, compared ordinally (a stable insertion sort: a tie keeps the order given), so that the
        answer never depends on the culture of the machine. A culture sort puts a and B where an ordinal one puts B and a.
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$InputObject, [Parameter(Mandatory)][scriptblock]$Key)

    $sorted = [System.Collections.Generic.List[object]]::new()
    foreach ($one in $InputObject) {
        $text = [string](& $Key $one)
        $at = 0
        while ($at -lt $sorted.Count -and [string]::CompareOrdinal([string](& $Key $sorted[$at]), $text) -le 0) { $at++ }
        $sorted.Insert($at, $one)
    }
    , $sorted.ToArray()
}

function Find-WarmShellVm {
    <#
    .SYNOPSIS
        The VMs that could be the shell, at most 20 of them, ordered by name: the VM that the caller names (read alone, found or not), or every VM of the twin group
        that carries the tag that names the role warm-shell (the tag is only read, and its name and value are compared exactly).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][string]$VmId)

    if ($PSBoundParameters.ContainsKey('VmId') -and $null -ne $VmId) {
        try { return , @((Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path $VmId)) }
        catch {
            if ($_.Exception -is [ScanAzRestFailed] -and $_.Exception.StatusCode -eq 404) { return , @([pscustomobject]@{ id = $VmId; name = $null; notFound = $true }) }
            throw
        }
    }
    $path = "/subscriptions/$($Context.Twin.SubscriptionId)/resourceGroups/$($Context.Twin.ResourceGroup)/providers/Microsoft.Compute/virtualMachines"
    $all = @((Get-RestPagedItem -Context $Context -Door 'Twin' -Path $path -MaxPage $script:MaxVmPages).Item)
    $tagged = [System.Collections.Generic.List[object]]::new()
    foreach ($vm in $all) {
        $tags = Get-WarmShellMember -InputObject $vm -Name 'tags'
        $pairs = @()
        if ($tags -is [System.Collections.IDictionary]) { $pairs = @($tags.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Key; Value = $_.Value } }) }
        elseif ($null -ne $tags -and $tags -isnot [string]) { $pairs = @($tags.PSObject.Properties | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Value = $_.Value } }) }
        foreach ($pair in $pairs) {
            if ([string]::Equals($pair.Name, 'forge-role', [System.StringComparison]::Ordinal) -and $pair.Value -is [string] -and [string]::Equals($pair.Value, 'warm-shell', [System.StringComparison]::Ordinal)) { $tagged.Add($vm); break }
        }
    }
    $ordered = Get-WarmShellOrdinalOrder -InputObject $tagged.ToArray() -Key { param($vm) Get-WarmShellText -InputObject $vm -Name 'name' }
    , @($ordered | Select-Object -First $script:MaxCandidates)
}

function New-WarmShellFinding {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Title, [AllowNull()][string]$ResourceRef)

    $finding = [ordered]@{ id = $Id; severity = 'info'; category = 'advisory'; title = $Title }
    if (-not [string]::IsNullOrEmpty($ResourceRef)) { $finding['resourceRef'] = $ResourceRef }
    $finding
}

# ---- Find-WarmShell ----

function Find-WarmShell {
    <#
    .SYNOPSIS
        Looks for a warm shell that the restored OS disk can be swapped into, reading only.

    .DESCRIPTION
        Mode off looks at nothing: no call is made. Otherwise the restored disk is read, then the VMs that could be the shell (the one named by -VmId, or every VM of
        the twin group that carries the tag that names the role warm-shell), the OS disk of each and, once, the compute SKUs of the region; the rules
        are judged for each (see the header of the module). The first compatible shell by name is the answer.
        prefer: no compatible shell is State none with an info finding, and the provider takes the normal attach path. require: no compatible shell is State
        unavailable with the reason shell-incompatible, and Detail names the rules. Nothing is ever written, and an error of a read (a 500, a deadline) reaches the
        caller: a refusal to read is no answer.

    .PARAMETER Context
        A stage context: Twin.SubscriptionId, Twin.ResourceGroup and SourceCellRg.

    .PARAMETER RestoredDisk
        The restored OS disk: its id, or the object that Get-AzureBackupRestoredDisk returns (an id member); not needed for the mode off. It has to be a disk of the twin group that no machine holds,
        otherwise it is an ArgumentException for RestoredDisk before any other call (Read-WarmShellRestoredDisk).

    .PARAMETER Mode
        off, prefer or require.

    .PARAMETER VmId
        The id of the shell, when the caller names it (options.warmShell.vmId); it does not have to carry the tag.

    .OUTPUTS
        Mode, State (off, found, none or unavailable), Reason (shell-incompatible or $null), Detail, Shell (Id, Name, Location, Zones, Size, OsDiskId, or $null),
        Candidate (Id, Name, Compatible, FailedRule), FailedRule (the names that stopped every candidate) and Findings (closed restore-provider-result findings).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowNull()][object]$RestoredDisk,
        [Parameter(Mandatory)][ValidateSet('off', 'prefer', 'require', IgnoreCase = $false)][string]$Mode,
        [AllowNull()][string]$VmId
    )

    if ([string]::Equals($Mode, 'off', [System.StringComparison]::Ordinal)) {
        return [pscustomobject][ordered]@{ Mode = $Mode; State = 'off'; Reason = $null; Detail = $null; Shell = $null; Candidate = @(); FailedRule = [string[]]@(); Findings = @() }
    }
    $isRequire = [string]::Equals($Mode, 'require', [System.StringComparison]::Ordinal)
    if (-not $isRequire -and -not [string]::Equals($Mode, 'prefer', [System.StringComparison]::Ordinal)) { throw [System.ArgumentException]::new('The mode is off, prefer or require.', 'Mode') }
    $diskId = Get-WarmShellResourceId -Value $RestoredDisk -Type 'disks' -Name 'RestoredDisk'
    $explicit = $null
    if ($PSBoundParameters.ContainsKey('VmId') -and $null -ne $VmId) { $explicit = Get-WarmShellResourceId -Value $VmId -Type 'virtualMachines' -Name 'VmId' }

    $disk = Get-WarmShellDiskFact -Disk (Read-WarmShellRestoredDisk -Context $Context -DiskId $diskId)
    $vm = $(if ($null -ne $explicit) { Find-WarmShellVm -Context $Context -VmId $explicit } else { Find-WarmShellVm -Context $Context })
    $cache = [pscustomobject]@{ Loaded = $false; Entry = @() }
    $candidate = [System.Collections.Generic.List[object]]::new()
    $chosen = $null
    foreach ($one in $vm) {
        if ($null -ne (Get-WarmShellMember -InputObject $one -Name 'notFound')) {
            $candidate.Add([pscustomobject][ordered]@{ Id = (Get-WarmShellText -InputObject $one -Name 'id'); Name = $null; Compatible = $false; FailedRule = [string[]]@('not-found') })
            continue
        }
        $verdict = Test-WarmShellCandidate -Context $Context -Disk $disk -Vm $one -Cache $cache
        $compatible = ($verdict.FailedRule.Count -eq 0)
        $candidate.Add([pscustomobject][ordered]@{ Id = $verdict.Shell.Id; Name = $verdict.Shell.Name; Compatible = $compatible; FailedRule = $verdict.FailedRule })
        if ($compatible -and $null -eq $chosen) { $chosen = $verdict.Shell }
    }
    if ($null -ne $chosen) {
        return [pscustomobject][ordered]@{ Mode = $Mode; State = 'found'; Reason = $null; Detail = $null; Shell = $chosen; Candidate = @($candidate.ToArray()); FailedRule = [string[]]@(); Findings = @() }
    }
    $rule = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($one in $candidate) { foreach ($name in $one.FailedRule) { [void]$rule.Add($name) } }
    if ($candidate.Count -eq 0) { [void]$rule.Add('no-candidate') }
    $names = ($rule -join ', ')
    if ($isRequire) {
        return [pscustomobject][ordered]@{
            Mode = $Mode; State = 'unavailable'; Reason = 'shell-incompatible'; Detail = "No warm shell can take the restored disk; the rules that stopped it: $names."
            Shell = $null; Candidate = @($candidate.ToArray()); FailedRule = [string[]]$rule; Findings = @()
        }
    }
    $finding = New-WarmShellFinding -Id 'warm-shell-skipped' -Title "No warm shell can take the restored disk (the rules that stopped it: $names), so the restored disks are attached to a new VM instead."
    [pscustomobject][ordered]@{
        Mode = $Mode; State = 'none'; Reason = $null; Detail = "No warm shell can take the restored disk; the rules that stopped it: $names."
        Shell = $null; Candidate = @($candidate.ToArray()); FailedRule = [string[]]$rule; Findings = @($finding)
    }
}

# ---- Invoke-WarmShellSwap ----

function Get-WarmShellPowerState {
    <#
    .SYNOPSIS
        The power state of a VM read with its instance view (PowerState/running, PowerState/deallocated and so on), or $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Vm)

    $view = Get-WarmShellMember -InputObject (Get-WarmShellMember -InputObject $Vm -Name 'properties') -Name 'instanceView'
    $status = Get-WarmShellMember -InputObject $view -Name 'statuses'
    if ($status -isnot [System.Collections.IList]) { return $null }
    foreach ($one in $status) {
        $code = Get-WarmShellText -InputObject $one -Name 'code'
        if ($null -ne $code -and $code.StartsWith('PowerState/', [System.StringComparison]::Ordinal)) { return $code }
    }
    $null
}

function Read-WarmShellVm {
    <#
    .SYNOPSIS
        Reads a VM with its instance view.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$VmId)

    Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path $VmId -UriParameter @{ '$expand' = 'instanceView' }
}

function Wait-WarmShellVm {
    <#
    .SYNOPSIS
        Reads the VM every -IntervalSeconds until -Until (called with the VM and -Argument) says yes about it, and returns the VM; the wait never goes past -Limit
        (a System.TimeoutException).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VmId,
        [Parameter(Mandatory)][scriptblock]$Until,
        [AllowNull()][object]$Argument,
        [Parameter(Mandatory)][datetime]$Limit,
        [Parameter(Mandatory)][double]$IntervalSeconds,
        [Parameter(Mandatory)][scriptblock]$Clock,
        [Parameter(Mandatory)][scriptblock]$Sleep
    )

    while ($true) {
        $vm = Read-WarmShellVm -Context $Context -VmId $VmId
        if (& $Until $vm $Argument) { return $vm }
        $left = ($Limit - (Get-WarmShellNow -Clock $Clock)).TotalSeconds
        if ($left -le 0) { throw [System.TimeoutException]::new('The wait ran out of time.') }
        & $Sleep ([math]::Min([double]$IntervalSeconds, [double]$left))
    }
}

function Get-WarmShellDisk {
    <#
    .SYNOPSIS
        Reads each restored disk and sorts them into the one OS disk (it holds an OS type) and the data disks with their LUNs: a LUN that the caller gave on an object
        (lun or Lun), and the lowest free LUN, in the order of the disk names, for the others. Anything else is an ArgumentException before a write.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$RestoredDisk)

    if ($RestoredDisk.Count -lt 1 -or $RestoredDisk.Count -gt 64) { throw [System.ArgumentException]::new('Give the restored OS disk and its data disks: one to 64 disks.', 'RestoredDisk') }
    $os = [System.Collections.Generic.List[object]]::new()
    $data = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($one in $RestoredDisk) {
        $id = Get-WarmShellResourceId -Value $one -Type 'disks' -Name 'RestoredDisk'
        if (-not $seen.Add($id)) { throw [System.ArgumentException]::new('A disk is given twice.', 'RestoredDisk') }
        $lun = $null
        foreach ($key in @('lun', 'Lun')) {
            $given = Get-WarmShellMember -InputObject $one -Name $key
            if ($null -ne $given -and $null -eq $lun) {
                $lun = Get-WarmShellWholeNumber -Value $given
                if ($null -eq $lun -or $lun -lt 0 -or $lun -gt 63) { throw [System.ArgumentException]::new('A LUN is a whole number from 0 to 63.', 'RestoredDisk') }
            }
        }
        $fact = Get-WarmShellDiskFact -Disk (Read-WarmShellRestoredDisk -Context $Context -DiskId $id)
        $entry = [pscustomobject]@{ Id = $id; Name = $fact.Name; Lun = $lun; OsType = $fact.OsType }
        if ($null -ne $fact.OsType) { $os.Add($entry) } else { $data.Add($entry) }
    }
    if ($os.Count -ne 1) { throw [System.ArgumentException]::new('Exactly one of the restored disks is an OS disk (it holds an OS type).', 'RestoredDisk') }
    $used = [System.Collections.Generic.HashSet[long]]::new()
    foreach ($entry in $data) {
        if ($null -ne $entry.Lun -and -not $used.Add([long]$entry.Lun)) { throw [System.ArgumentException]::new('Two data disks have the same LUN.', 'RestoredDisk') }
    }
    $next = 0L
    foreach ($entry in (Get-WarmShellOrdinalOrder -InputObject $data.ToArray() -Key { param($one) $one.Name })) {
        if ($null -ne $entry.Lun) { continue }
        while ($used.Contains($next)) { $next++ }
        $entry.Lun = $next
        [void]$used.Add($next)
    }
    $byLun = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($data | Sort-Object -Property @{ Expression = { [long]$_.Lun } })) { $byLun.Add($entry) }
    [pscustomobject][ordered]@{ Os = $os[0]; Data = $byLun.ToArray() }
}

function ConvertTo-WarmShellStorageBody {
    <#
    .SYNOPSIS
        The PATCH body that sets the storage profile of a VM: the OS disk (attached, by id) and the data disks (by id and LUN, replacing the list). It holds nothing
        else: no tag, no name, no size.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OsDiskId,
        [AllowNull()][string]$OsType,
        [AllowNull()][string]$Caching,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$DataDisk
    )

    $osDisk = [ordered]@{ createOption = 'Attach'; managedDisk = [ordered]@{ id = $OsDiskId } }
    if (-not [string]::IsNullOrEmpty($OsType)) { $osDisk['osType'] = $OsType }
    if (-not [string]::IsNullOrEmpty($Caching)) { $osDisk['caching'] = $Caching }
    $list = @(foreach ($one in $DataDisk) { [ordered]@{ lun = [int]$one.Lun; createOption = 'Attach'; managedDisk = [ordered]@{ id = $one.Id } } })
    [ordered]@{ properties = [ordered]@{ storageProfile = [ordered]@{ osDisk = $osDisk; dataDisks = $list } } }
}

function Invoke-WarmShellStep {
    <#
    .SYNOPSIS
        The three writes and their waits, in order: deallocate (unless it is off or the shell is stopped), the swap of the storage profile, and start (unless it runs).
        It sets Step on the state as it goes, so that a failure says where it was, and the instants on it, so that the caller can time each step.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$State
    )

    $vmId = $State.ShellId
    $deallocated = { param($vm) [string]::Equals((Get-WarmShellPowerState -Vm $vm), 'PowerState/deallocated', [System.StringComparison]::Ordinal) }
    $running = { param($vm) [string]::Equals((Get-WarmShellPowerState -Vm $vm), 'PowerState/running', [System.StringComparison]::Ordinal) }
    $swapped = {
        param($vm, $osId)
        $storage = Get-WarmShellMember -InputObject (Get-WarmShellMember -InputObject $vm -Name 'properties') -Name 'storageProfile'
        $current = Get-WarmShellText -InputObject (Get-WarmShellMember -InputObject (Get-WarmShellMember -InputObject $storage -Name 'osDisk') -Name 'managedDisk') -Name 'id'
        $provisioning = Get-WarmShellText -InputObject (Get-WarmShellMember -InputObject $vm -Name 'properties') -Name 'provisioningState'
        if ([string]::Equals($provisioning, 'Failed', [System.StringComparison]::Ordinal)) { throw [System.InvalidOperationException]::new('The service reports that the update of the VM failed.') }
        [string]::Equals($provisioning, 'Succeeded', [System.StringComparison]::Ordinal) -and (Test-WarmShellSameText -Left $current -Right $osId)
    }
    $wait = @{ Context = $Context; VmId = $vmId; Limit = $State.Limit; IntervalSeconds = $State.Interval; Clock = $State.Clock; Sleep = $State.Sleep }

    $State.Step = 'stop'
    if ($State.StopBeforeSwap -and -not (& $deallocated $State.Before)) {
        [void](Invoke-TwinResourceRest -Context $Context -Method 'POST' -Path "$vmId/deallocate")
        [void](Wait-WarmShellVm @wait -Until $deallocated -Argument $null)
    }
    $State.Stopped = Get-WarmShellNow -Clock $State.Clock

    $State.Step = 'swap'
    $State.Patched = $true
    [void](Invoke-TwinResourceRest -Context $Context -Method 'PATCH' -Path $vmId -Body $State.SwapBody)
    [void](Wait-WarmShellVm @wait -Until $swapped -Argument $State.OsDiskId)
    $State.Swapped = Get-WarmShellNow -Clock $State.Clock

    $State.Step = 'start'
    $now = Read-WarmShellVm -Context $Context -VmId $vmId
    if (-not (& $running $now)) { [void](Invoke-TwinResourceRest -Context $Context -Method 'POST' -Path "$vmId/start") }
    [void](Wait-WarmShellVm @wait -Until $running -Argument $null)
    $State.Running = Get-WarmShellNow -Clock $State.Clock
}

function Restore-WarmShellOriginal {
    <#
    .SYNOPSIS
        Best effort: puts the original OS disk and data disks back with one PATCH and waits until the original OS disk is attached. Returns $true when it is,
        $false when the PATCH or the wait failed (an error of the door that is a refusal is thrown again).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$State)

    $reattached = {
        param($vm, $original)
        $storage = Get-WarmShellMember -InputObject (Get-WarmShellMember -InputObject $vm -Name 'properties') -Name 'storageProfile'
        $current = Get-WarmShellText -InputObject (Get-WarmShellMember -InputObject (Get-WarmShellMember -InputObject $storage -Name 'osDisk') -Name 'managedDisk') -Name 'id'
        $provisioning = Get-WarmShellText -InputObject (Get-WarmShellMember -InputObject $vm -Name 'properties') -Name 'provisioningState'
        [string]::Equals($provisioning, 'Succeeded', [System.StringComparison]::Ordinal) -and (Test-WarmShellSameText -Left $current -Right $original)
    }
    try {
        [void](Invoke-TwinResourceRest -Context $Context -Method 'PATCH' -Path $State.ShellId -Body $State.OriginalBody)
        $limit = (Get-WarmShellNow -Clock $State.Clock).AddSeconds($script:RevertSeconds)
        [void](Wait-WarmShellVm -Context $Context -VmId $State.ShellId -Until $reattached -Argument $State.OriginalId -Limit $limit -IntervalSeconds $State.Interval -Clock $State.Clock -Sleep $State.Sleep)
        return $true
    }
    catch {
        if ($script:RefusedErrorId.Contains([string]$_.FullyQualifiedErrorId)) { throw }
        return $false
    }
}

function Invoke-WarmShellSwap {
    <#
    .SYNOPSIS
        Swaps the restored OS disk into the warm shell, attaches the restored data disks and runs the shell, and measures the time.

    .DESCRIPTION
        Through Invoke-TwinResourceRest only: the shell is read with its instance view; then, in this order, a deallocate (when -StopBeforeSwap is on and the shell is
        not stopped already), one PATCH of its storage profile (the restored OS disk attached by id, the restored data disks by id and LUN, nothing else), and a start
        (unless it runs); after each write the shell is read until the change shows. The time from the first request until the shell runs the restored disk is the
        measurement restore.warmshell.swap (seconds, forge-timer, built with New-StageMeasurement); DataReadyAt is that instant; the finding warm-shell-swap carries
        the stop, swap and start seconds in its title and says that the swap approximates live mount and that the time is measured.
        A step that fails or runs out of -TimeoutSeconds puts the original OS and data disks back with one PATCH (best effort; Reattached says whether it worked, and Detail
        says it in words) and the answer is State unavailable with the reason engine-error. A refusal of a door (a shell outside the twin group: TwinWriteRefused, an
        AzureBackupWriteRefused) and a passed deadline of the context (ScanDeadlineExceeded) are never caught: they reach the caller, who turns the deadline into a timeout.

    .PARAMETER Context
        A stage context.

    .PARAMETER Shell
        The shell: the object that Find-WarmShell returned (its Id), or the id of the VM.

    .PARAMETER RestoredDisk
        The restored disks: the OS disk and the data disks, each an id or an object with an id and, for a data disk, a lun; the disks are read, and the one that holds an OS
        type is the OS disk. Each has to be a disk of the twin group that no machine holds: a disk of the source group, of another group or subscription, or one that a machine
        holds, is an ArgumentException for RestoredDisk before the first write (Read-WarmShellRestoredDisk).

    .PARAMETER TimeoutSeconds
        The time allowed for the whole swap, 1 to 86400; 1800 by default.

    .PARAMETER StopBeforeSwap
        Deallocate the shell first (options.warmShell.stopBeforeSwap); on by default.

    .PARAMETER PollIntervalSeconds
        The time between two reads of the shell, more than 0 and at most 300; 5 by default.

    .PARAMETER SleepScript
        A script block that waits the number of seconds it is given (a double); Start-Sleep by default.

    .PARAMETER NowScript
        A script block that returns the current UTC time; the clock by default.

    .OUTPUTS
        State (completed or unavailable), Reason, Detail, Step (where it stopped, or $null), ShellId, OsDiskId, DataDiskId, DataReadyAt, StopSeconds, SwapSeconds,
        StartSeconds, TotalSeconds, Reattached ($true or $false after a failed swap, $null when nothing was changed), Measurements and Findings.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][object]$Shell,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$RestoredDisk,
        [double]$TimeoutSeconds = 1800,
        [bool]$StopBeforeSwap = $true,
        [double]$PollIntervalSeconds = 5,
        [scriptblock]$SleepScript,
        [scriptblock]$NowScript
    )

    if ([double]::IsNaN($TimeoutSeconds) -or $TimeoutSeconds -lt 1 -or $TimeoutSeconds -gt 86400) { throw [System.ArgumentOutOfRangeException]::new('TimeoutSeconds', 'The time allowed is from 1 to 86400 seconds.') }
    if ([double]::IsNaN($PollIntervalSeconds) -or $PollIntervalSeconds -le 0 -or $PollIntervalSeconds -gt 300) { throw [System.ArgumentOutOfRangeException]::new('PollIntervalSeconds', 'The interval is more than 0 and at most 300 seconds.') }
    $swapVmId = Get-WarmShellResourceId -Value $Shell -Type 'virtualMachines' -Name 'Shell'
    $clock = $NowScript
    if ($null -eq $clock) { $clock = { [datetime]::UtcNow } }
    $sleep = $SleepScript
    if ($null -eq $sleep) { $sleep = { param([double]$Seconds) Start-Sleep -Milliseconds ([int][math]::Ceiling($Seconds * 1000.0)) } }

    $before = Read-WarmShellVm -Context $Context -VmId $swapVmId
    $disk = Get-WarmShellDisk -Context $Context -RestoredDisk $RestoredDisk
    $storage = Get-WarmShellMember -InputObject (Get-WarmShellMember -InputObject $before -Name 'properties') -Name 'storageProfile'
    $originalOs = Get-WarmShellMember -InputObject $storage -Name 'osDisk'
    $originalId = Get-WarmShellText -InputObject (Get-WarmShellMember -InputObject $originalOs -Name 'managedDisk') -Name 'id'
    if ([string]::IsNullOrEmpty($originalId)) { throw [System.ArgumentException]::new('The shell has no managed OS disk that could be put back.', 'Shell') }
    $originalData = Get-WarmShellMember -InputObject $storage -Name 'dataDisks'
    $originalDataList = @(if ($originalData -is [System.Collections.IList]) { $originalData })
    $caching = Get-WarmShellText -InputObject $originalOs -Name 'caching'

    $started = Get-WarmShellNow -Clock $clock
    $state = [pscustomobject]@{
        ShellId        = $swapVmId
        OsDiskId       = $disk.Os.Id
        OriginalId     = $originalId
        Before         = $before
        StopBeforeSwap = $StopBeforeSwap
        Limit          = $started.AddSeconds($TimeoutSeconds)
        Interval       = $PollIntervalSeconds
        Clock          = $clock
        Sleep          = $sleep
        Step           = $null
        Patched        = $false
        Stopped        = $null
        Swapped        = $null
        Running        = $null
        SwapBody       = (ConvertTo-WarmShellStorageBody -OsDiskId $disk.Os.Id -OsType $disk.Os.OsType -Caching $caching -DataDisk @($disk.Data))
        OriginalBody   = [ordered]@{ properties = [ordered]@{ storageProfile = [ordered]@{ osDisk = $originalOs; dataDisks = $originalDataList } } }
    }
    try { Invoke-WarmShellStep -Context $Context -State $state }
    catch {
        $record = $_
        if ($script:RefusedErrorId.Contains([string]$record.FullyQualifiedErrorId)) { throw }
        $reattached = $null
        if ($state.Patched) { $reattached = Restore-WarmShellOriginal -Context $Context -State $state }
        $kind = $(if ($record.Exception -is [System.TimeoutException]) { 'timeout' } else { [regex]::Replace($record.Exception.GetType().Name, '[^A-Za-z0-9._-]', '-', $script:Invariant) })
        $outcome = $(if ($null -eq $reattached) { 'The disks of the shell were not changed.' } elseif ($reattached) { 'The original OS disk is attached again.' } else { 'The original OS disk could not be put back; check the shell.' })
        return [pscustomobject][ordered]@{
            State        = 'unavailable'
            Reason       = 'engine-error'
            Detail       = "The warm-shell swap failed in the step $($state.Step) ($kind). $outcome"
            Step         = $state.Step
            ShellId      = $swapVmId
            OsDiskId     = $disk.Os.Id
            DataDiskId   = @($disk.Data | ForEach-Object { $_.Id })
            DataReadyAt  = $null
            StopSeconds  = $null
            SwapSeconds  = $null
            StartSeconds = $null
            TotalSeconds = $null
            Reattached   = $reattached
            Measurements = @()
            Findings     = @()
        }
    }

    $stop = Get-WarmShellRound -Seconds (($state.Stopped - $started).TotalSeconds)
    $swap = Get-WarmShellRound -Seconds (($state.Swapped - $state.Stopped).TotalSeconds)
    $start = Get-WarmShellRound -Seconds (($state.Running - $state.Swapped).TotalSeconds)
    $total = Get-WarmShellRound -Seconds (($state.Running - $started).TotalSeconds)
    $measurement = New-StageMeasurement -Name 'restore.warmshell.swap' -Value $total -Unit 's' -Source 'forge-timer' -ObservedAt ([datetimeoffset]$state.Running)
    $title = 'Warm-shell disk swap measured: ' + (Format-WarmShellDuration -Seconds $total) + ' s from the first request until the shell ran the restored disk (stop ' +
    (Format-WarmShellDuration -Seconds $stop) + ' s, swap ' + (Format-WarmShellDuration -Seconds $swap) + ' s, start ' + (Format-WarmShellDuration -Seconds $start) +
    ' s). This approximates live mount: the restored disks are swapped into a pre-staged VM, and the time is measured, not assumed.'
    [pscustomobject][ordered]@{
        State        = 'completed'
        Reason       = $null
        Detail       = $null
        Step         = $null
        ShellId      = $swapVmId
        OsDiskId     = $disk.Os.Id
        DataDiskId   = @($disk.Data | ForEach-Object { $_.Id })
        DataReadyAt  = $state.Running
        StopSeconds  = $stop
        SwapSeconds  = $swap
        StartSeconds = $start
        TotalSeconds = $total
        Reattached   = $null
        Measurements = @($measurement)
        Findings     = @((New-WarmShellFinding -Id 'warm-shell-swap' -Title $title -ResourceRef $swapVmId))
    }
}

Export-ModuleMember -Function Find-WarmShell, Invoke-WarmShellSwap
