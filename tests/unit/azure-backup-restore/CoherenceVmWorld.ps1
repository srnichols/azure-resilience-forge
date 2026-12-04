#Requires -Version 7.4

# A fake Azure for the restore provider azure-backup-vm: a Recovery Services vault with the protected VMs that a test names, their recovery points (a
# listing and a read of each), the twin group with its network, the permissions of an operator who may do everything, the compute SKU list, the usages, the role definition of the
# vault identity, and what the Backup service does when a restore is requested (a job per VM and the disks of the VM in the twin group). It is the fake az of
# tests/azure-backup-restore/_common.ps1 behind the real Invoke-ScanAzRest, so the real doors, the real executor and the real handlers run over it. Dot-source it from a BeforeAll after
# _common.ps1; it defines functions and nothing else.
#
# The replies of the fake run under the provider script, where a $script: variable is the scope of that script and not of the test: the state of the world is the one global variable
# CoherenceCloud, which New-CoherenceVmWorld sets and Remove-CoherenceVmWorld removes (a test file calls it in its AfterAll). Everything here is synthetic: no protected item and no recovery point was available to read, so no shape is observed (the shapes of real VM recovery points are the model). The ids use the all-ones subscription of the fixtures.
#
#   New-CoherenceVmWorld       the world for the VMs and the settings given; returns {Context, Az, Cloud, Option, ...}.
#   Get-CoherenceVmOption      the options of one VM (or of a batch), with the overrides given; $null removes an option.
#   Invoke-CoherenceVmProvider one call of the provider script over the world: {Output, Error}.
#   Get-CoherenceVmItemPath    the id of the protected item of a VM (the shape that a real read shows), and Get-CoherenceVmPointId the id of one of its points.
#   Remove-CoherenceVmWorld    removes the global table.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The replies of the fake az run under the provider script, where only a global variable reaches the state of the test.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helpers of the test build objects and routes in memory.')]
param()

function Get-CoherenceVmItemPath {
    param([Parameter(Mandatory)][string]$VaultId, [Parameter(Mandatory)][string]$Group, [Parameter(Mandatory)][string]$Name)
    "$VaultId/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;$Group;$Name/protectedItems/VM;iaasvmcontainerv2;$Group;$Name"
}

function Get-CoherenceVmPointId {
    param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [string]$Point = '')
    $entry = $World.Cloud.Vm[$Name]
    $pointName = $(if ($Point.Length -gt 0) { $Point } else { $entry.Point[0].Name })
    "$($entry.ItemPath)/recoveryPoints/$pointName"
}

function Get-CoherenceIso {
    param([Parameter(Mandatory)][datetime]$Value)
    $Value.ToUniversalTime().ToString('o', [cultureinfo]::InvariantCulture)
}

function Get-CoherenceCloudId {
    param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Name)
    "$($global:CoherenceCloud.Id.Group)/providers/$Type/$Name"
}

function Get-CoherenceProvisioningState {
    param([Parameter(Mandatory)][string]$Path)
    $setting = $global:CoherenceCloud.S
    if ($Path -match '/virtualMachines/') { return $setting.VmState }
    if ($Path -match '/networkInterfaces/') { return $setting.NicState }
    if ($Path -match '/storageAccounts/') { return $setting.StagingState }
    'Succeeded'
}

# The resource exists from now on: a read answers it, and so does its tags read (the tag proof of the cleanup handlers reads them).
function Register-CoherenceResource {
    param([Parameter(Mandatory)][string]$Path, [AllowNull()][object]$Body)
    $cloud = $global:CoherenceCloud
    $tags = [ordered]@{}
    $properties = [ordered]@{}
    $extra = [ordered]@{}
    if ($Body -is [System.Collections.IDictionary]) {
        if ($Body.Contains('tags') -and $Body['tags'] -is [System.Collections.IDictionary]) { foreach ($key in $Body['tags'].Keys) { $tags[$key] = $Body['tags'][$key] } }
        if ($Body.Contains('properties') -and $Body['properties'] -is [System.Collections.IDictionary]) { foreach ($key in $Body['properties'].Keys) { $properties[$key] = $Body['properties'][$key] } }
        foreach ($key in @('zones', 'location', 'sku', 'kind', 'managedBy')) { if ($Body.Contains($key)) { $extra[$key] = $Body[$key] } }
    }
    if (-not $properties.Contains('provisioningState')) { $properties['provisioningState'] = (Get-CoherenceProvisioningState -Path $Path) }
    $resource = [ordered]@{ id = $Path; name = ($Path.Split('/'))[-1]; tags = $tags; properties = $properties }
    foreach ($key in $extra.Keys) { $resource[$key] = $extra[$key] }
    $cloud.Resource[$Path.ToLowerInvariant()] = $resource
    $escaped = [regex]::Escape($Path)
    [void](Set-AzRestRoutes -State $cloud.Az -Route @(
            @{ Method = 'GET'; Pattern = "$escaped`$"; Body = $resource }
            @{ Method = 'GET'; Pattern = "$escaped/providers/Microsoft\.Resources/tags/default`$"; Body = @{ properties = @{ tags = $tags } } }
        ))
    $resource
}

function Unregister-CoherenceResource {
    param([Parameter(Mandatory)][string]$Path)
    $cloud = $global:CoherenceCloud
    [void]$cloud.Resource.Remove($Path.ToLowerInvariant())
    $escaped = [regex]::Escape($Path)
    [void](Set-AzRestRoutes -State $cloud.Az -Route @(
            @{ Method = 'GET'; Pattern = "$escaped`$"; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }
            @{ Method = 'GET'; Pattern = "$escaped/providers/Microsoft\.Resources/tags/default`$"; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }
        ))
}

function Update-CoherenceTag {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][System.Collections.IDictionary]$Tag)
    $cloud = $global:CoherenceCloud
    $resource = $cloud.Resource[$Path.ToLowerInvariant()]
    $resource['tags'] = $Tag
    $escaped = [regex]::Escape($Path)
    [void](Set-AzRestRoutes -State $cloud.Az -Route @(
            @{ Method = 'GET'; Pattern = "$escaped`$"; Body = $resource }
            @{ Method = 'GET'; Pattern = "$escaped/providers/Microsoft\.Resources/tags/default`$"; Body = @{ properties = @{ tags = $Tag } } }
        ))
}

# The body of one recovery point of a VM: a point of the Recovery Services family with its tier entries (type and status), as ConvertTo-RestoreRecoveryPoint reads it.
function Get-CoherencePointBody {
    param([Parameter(Mandatory)][string]$VmName, [Parameter(Mandatory)][hashtable]$Point)
    $cloud = $global:CoherenceCloud
    $setting = $cloud.S
    $properties = [ordered]@{
        objectType               = 'IaasVMRecoveryPoint'
        osType                   = $setting.OsType
        virtualMachineSize       = $setting.VmSize
        recoveryPointTime        = $Point.Time
        recoveryPointType        = 'CrashConsistent'
        recoveryPointTierDetails = @($Point.Tier | ForEach-Object { @{ status = $_.status; type = $_.type } })
        sourceVMStorageType      = 'NormalStorage'
        isManagedVirtualMachine  = $true
    }
    if (-not $setting.EncryptedUnknown) { $properties['isSourceVMEncrypted'] = [bool]$setting.Encrypted }
    if (@($setting.Zone).Count -gt 0) { $properties['zones'] = @($setting.Zone) }
    if ($null -ne $setting.DiskConfiguration) { $properties['recoveryPointDiskConfiguration'] = $setting.DiskConfiguration }
    [ordered]@{ id = "$($cloud.Vm[$VmName].ItemPath)/recoveryPoints/$($Point.Name)"; name = $Point.Name; properties = $properties }
}

function Get-CoherenceJobBody {
    param([Parameter(Mandatory)][hashtable]$Job)
    $bag = [ordered]@{}
    $index = 0
    foreach ($disk in @($Job.Disk)) {
        $bag["Restored Disk $index"] = $disk
        $index++
    }
    $properties = [ordered]@{ operation = $Job.Operation; status = $Job.Status; entityFriendlyName = $Job.Entity; startTime = (Get-CoherenceIso -Value $Job.Start); extendedInfo = [ordered]@{ propertyBag = $bag } }
    if ($null -ne $Job.End) { $properties['endTime'] = (Get-CoherenceIso -Value $Job.End) }
    if ($Job.Status -ceq 'Failed') { $properties['errorDetails'] = @(@{ errorCode = 'UserErrorVmRestoreFailed'; errorString = 'the message of the service' }) }
    [ordered]@{ id = "$($global:CoherenceCloud.Id.Vault)/backupJobs/$($Job.Name)"; name = $Job.Name; properties = $properties }
}

# What the Backup service does when a restore of a point of a VM is requested: it starts a job and creates the disks of that VM in the twin group (and, for AlternateLocation, the VM).
function Start-CoherenceRestore {
    param([Parameter(Mandatory)][pscustomobject]$Call, [Parameter(Mandatory)][string]$VmName)
    $cloud = $global:CoherenceCloud
    $setting = $cloud.S
    $now = [datetime]::UtcNow
    $diskId = [System.Collections.Generic.List[string]]::new()
    $failed = $setting.JobStatusByVm.ContainsKey($VmName) -and $setting.JobStatusByVm[$VmName] -ceq 'Failed'
    $status = $(if ($setting.JobStatusByVm.ContainsKey($VmName)) { $setting.JobStatusByVm[$VmName] } else { $setting.JobStatus })
    if ($setting.DiskCreated) {
        $names = [System.Collections.Generic.List[string]]::new()
        $names.Add("${VmName}_osdisk_1_aaa")
        for ($index = 0; $index -lt $setting.DataDisk; $index++) { $names.Add(('{0}_datadisk_{1}_bbb' -f $VmName, $index)) }
        foreach ($name in $names) {
            $path = Get-CoherenceCloudId -Type 'Microsoft.Compute/disks' -Name $name
            $properties = [ordered]@{ timeCreated = (Get-CoherenceIso -Value $now.AddMilliseconds(5)); diskState = 'Unattached' }
            if ($name -like '*_osdisk_*') { $properties['osType'] = $setting.OsType }
            $body = @{ tags = @{}; properties = $properties }
            # a restored OS disk that a machine holds already (the Backup service reports it too): the setting names the machine
            if ($name -like '*_osdisk_*' -and $null -ne $setting.DiskManagedBy) { $body['managedBy'] = $setting.DiskManagedBy; $properties['diskState'] = 'Attached' }
            [void](Register-CoherenceResource -Path $path -Body $body)
            $diskId.Add($path)
        }
    }
    $cloud.DiskId[$VmName] = $diskId.ToArray()
    if ($Call.Body['properties']['recoveryType'] -ceq 'AlternateLocation') {
        $nicPath = Get-CoherenceCloudId -Type 'Microsoft.Network/networkInterfaces' -Name "nic-service-$VmName"
        [void](Register-CoherenceResource -Path $nicPath -Body @{ tags = @{}; properties = @{} })
        [void](Register-CoherenceResource -Path ([string]$Call.Body['properties']['targetVirtualMachineId']) -Body @{ tags = @{}; properties = @{ networkProfile = @{ networkInterfaces = @(@{ id = $nicPath }) } } })
    }
    if (-not $setting.JobListed) { return }
    # A job starts when its request arrives, never later: a job that starts in the future is "after the request" of every VM that a fast run restores next, and Find-VmRestoreJob adopts nothing when more than five jobs of the vault qualify.
    $end = $(if ($status -ceq 'InProgress') { $null } else { $now.AddMinutes(1) })
    $cloud.Job.Add(@{ Name = "job-restore-$VmName"; Operation = 'Restore'; Status = $status; Entity = $VmName; Start = $now; End = $end; Disk = $(if ($failed) { @() } else { $diskId.ToArray() }) })
}

function New-CoherenceVmWorld {
    param(
        [string[]]$VmName = @('vm-source-01'),
        [hashtable]$Setting = @{},
        [string]$RunId = 'dr-20261105-0a1b2c3d',
        [string]$ArtifactsDir = '',
        [string]$TwinRegion = 'westus'
    )
    $sub = '00000000-0000-0000-0000-000000000003'
    $twinRg = 'rg-forge-dt-test'
    $default = @{
        VmSize = 'Standard_D2s_v3'; SkuName = 'Standard_D2s_v3'; Family = 'standardDSv3Family'; Vcpu = '2'; OsType = 'Linux'; Encrypted = $false; EncryptedUnknown = $false; Zone = @()
        DiskConfiguration = @{ includedDiskList = @(0..3 | ForEach-Object { @{ name = "datadisk_$_"; lun = $_ } }) }; PointMissing = $false; VaultLocation = $TwinRegion; VaultIdentity = $false; VaultIdentityType = 'SystemAssigned'
        VaultCsr = $null; VaultCrr = $null; VaultRedundancy = $null; VaultTenant = $null; RoleDefined = $true; RoleList = $null; RoleListLater = $null; RoleListLaterAfter = 0; DiskManagedBy = $null
        Permission = @('*'); PermissionFail = $false; SkuRestricted = $false; UsageLimit = 100; UsageCurrent = 4; FamilyLimit = 100; FamilyCurrent = 4
        GroupMissing = $false; SubnetName = @('snet-compute'); DataDisk = 1; DiskCreated = $true; JobStatus = 'Completed'; JobStatusByVm = @{}
        JobListed = $true; VmState = 'Succeeded'; NicState = 'Succeeded'; StagingState = 'Succeeded'
        Throttle = @{}; PointList = @{}; ListPaging = $false; ListFail = $false; SourceVmBody = $null; SubscriptionTenant = $null; DeleteRefuse = @(); DeadlineAfterTrigger = 120; VaultSub = $null; PollThrottle = @{}
    }
    foreach ($key in $Setting.Keys) {
        if (-not $default.ContainsKey($key)) { throw "The world has no setting $key." }
        $default[$key] = $Setting[$key]
    }
    # The artifacts folder holds the lease of the provider, so a world that is not given one gets a folder of its own, and never the folder that every test shares.
    $artifacts = $(if ($ArtifactsDir.Length -gt 0) { $ArtifactsDir } else { (Join-Path $TestDrive ('coherence-artifacts-' + [guid]::NewGuid().ToString('N'))) })
    $context = New-RestoreTestContext -RunId $RunId -SubscriptionId $sub -TwinRg $twinRg -Region $TwinRegion -ArtifactsDir $artifacts
    $az = New-AzRestState
    $groupId = "/subscriptions/$sub/resourceGroups/$twinRg"
    $vaultSub = $(if ($null -ne $default.VaultSub) { $default.VaultSub } else { $sub })
    $vaultId = "/subscriptions/$vaultSub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv-test-01"
    $vnetId = "$groupId/providers/Microsoft.Network/virtualNetworks/vnet-twin"
    $vm = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $defaultPoint = @(@{ Name = '1103801683491530'; Time = '2026-11-03T14:09:19.4822901Z'; Tier = @(@{ type = 'InstantRP'; status = 'Valid' }, @{ type = 'HardenedRP'; status = 'Valid' }) })
    foreach ($name in $VmName) {
        $points = @(if ($default.PointList.ContainsKey($name)) { $default.PointList[$name] } else { $defaultPoint })
        $vm[$name] = @{ Name = $name; Id = "/subscriptions/$sub/resourceGroups/rg-source/providers/Microsoft.Compute/virtualMachines/$name"; ItemPath = (Get-CoherenceVmItemPath -VaultId $vaultId -Group 'rg-source' -Name $name); Point = $points }
    }
    $global:CoherenceCloud = @{
        S         = $default
        Az        = $az
        Context   = $context
        Vm        = $vm
        Id        = @{ Sub = $sub; Group = $groupId; Vnet = $vnetId; Vault = $vaultId; PrincipalId = '22222222-2222-2222-2222-222222222222'; RoleId = "/subscriptions/$sub/providers/Microsoft.Authorization/roleDefinitions/33333333-3333-3333-3333-333333333333"; RoleName = 'Forge Backup VM Restore Target' }
        Resource  = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        Job       = [System.Collections.Generic.List[hashtable]]::new()
        Post      = [System.Collections.Generic.List[object]]::new()
        Deleted   = [System.Collections.Generic.List[string]]::new()
        DiskId    = @{}
        Throttled = @{}
        PollThrottled = @{}
        RoleRead  = 0
    }
    $cloud = $global:CoherenceCloud
    $group = [regex]::Escape($groupId)
    $vault = [regex]::Escape($vaultId)
    $notFound = @{ Status = 404; Code = 'ResourceNotFound' }
    [void](Set-AzRestRoutes -State $az -Route @(@{ Method = 'GET'; Pattern = "$group/providers/.*`$"; Fail = $notFound }))
    $route = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($name in @($default.DeleteRefuse)) { $route.Add(@{ Method = 'DELETE'; Pattern = "/$([regex]::Escape($name))`$"; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }) }
    if ($default.PermissionFail) { $route.Add(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }) }
    else { $route.Add(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Reply = { @{ value = @(@{ actions = @($global:CoherenceCloud.S.Permission); notActions = @() }) } } }) }
    foreach ($name in $VmName) {
        $entry = $vm[$name]
        $item = [regex]::Escape($entry.ItemPath)
        # the list of the points of the item (a second page when the setting says so), each point by its id, and the restore of a point
        $route.Add(@{ Method = 'GET'; Pattern = "$item/recoveryPoints`$"; RequireParameter = '$skipToken'; Reply = {
                    param($call)
                    $path = $call.Path
                    $vmKey = @($global:CoherenceCloud.Vm.Keys | Where-Object { $path.StartsWith($global:CoherenceCloud.Vm[$_].ItemPath, [System.StringComparison]::OrdinalIgnoreCase) })[0]
                    $points = @($global:CoherenceCloud.Vm[$vmKey].Point)
                    @{ value = @($points | Select-Object -Skip 1 | ForEach-Object { Get-CoherencePointBody -VmName $vmKey -Point $_ }) }
                } })
        $route.Add(@{ Method = 'GET'; Pattern = "$item/recoveryPoints`$"; Reply = {
                    param($call)
                    $cloud = $global:CoherenceCloud
                    $path = $call.Path
                    $vmKey = @($cloud.Vm.Keys | Where-Object { $path.StartsWith($cloud.Vm[$_].ItemPath, [System.StringComparison]::OrdinalIgnoreCase) })[0]
                    $points = @($cloud.Vm[$vmKey].Point)
                    if ($cloud.S.ListPaging -and $points.Count -gt 1) {
                        return @{ value = @(Get-CoherencePointBody -VmName $vmKey -Point $points[0]); nextLink = "https://management.azure.com$path`?api-version=2026-10-01&`$skipToken=page2" }
                    }
                    @{ value = @($points | ForEach-Object { Get-CoherencePointBody -VmName $vmKey -Point $_ }) }
                } })
        foreach ($point in @($entry.Point)) {
            $pointPath = [regex]::Escape("$($entry.ItemPath)/recoveryPoints/$($point.Name)") + '$'
            if ($default.PointMissing) { $route.Add(@{ Method = 'GET'; Pattern = $pointPath; Fail = $notFound }) }
            else {
                $route.Add(@{ Method = 'GET'; Pattern = $pointPath; Reply = {
                            param($call)
                            $cloud = $global:CoherenceCloud
                            $path = $call.Path
                            $vmKey = @($cloud.Vm.Keys | Where-Object { $path.StartsWith($cloud.Vm[$_].ItemPath, [System.StringComparison]::OrdinalIgnoreCase) })[0]
                            $pointName = ($path.Split('/'))[-1]
                            Get-CoherencePointBody -VmName $vmKey -Point @($cloud.Vm[$vmKey].Point | Where-Object { $_.Name -ceq $pointName })[0]
                        } })
            }
        }
        $route.Add(@{ Method = 'POST'; Pattern = "$item/recoveryPoints/[^/]+/restore`$"; Reply = {
                    param($call)
                    $cloud = $global:CoherenceCloud
                    $path = $call.Path
                    $vmKey = @($cloud.Vm.Keys | Where-Object { $path.StartsWith($cloud.Vm[$_].ItemPath, [System.StringComparison]::OrdinalIgnoreCase) })[0]
                    $cloud.Post.Add($call)
                    $limit = [datetime]::UtcNow.AddSeconds($cloud.S.DeadlineAfterTrigger)
                    if ($cloud.S.DeadlineAfterTrigger -gt 0 -and ($null -eq $cloud.Context.DeadlineUtc -or $cloud.Context.DeadlineUtc -gt $limit)) { $cloud.Context.DeadlineUtc = $limit }
                    Start-CoherenceRestore -Call $call -VmName $vmKey
                    $null
                } })
    }
    $route.Add(@{ Method = 'GET'; Pattern = "$vault`$"; Reply = {
                $cloud = $global:CoherenceCloud
                $properties = [ordered]@{ provisioningState = 'Succeeded'; publicNetworkAccess = 'Enabled' }
                if ($null -ne $cloud.S.VaultCsr) { $properties['restoreSettings'] = @{ crossSubscriptionRestoreSettings = @{ crossSubscriptionRestoreState = $cloud.S.VaultCsr } } }
                if ($null -ne $cloud.S.VaultRedundancy -or $null -ne $cloud.S.VaultCrr) { $properties['redundancySettings'] = @{ standardTierStorageRedundancy = $cloud.S.VaultRedundancy; crossRegionRestore = $cloud.S.VaultCrr } }
                $body = [ordered]@{ id = $cloud.Id.Vault; name = 'rsv-test-01'; location = $cloud.S.VaultLocation; properties = $properties }
                if ($cloud.S.VaultIdentity) {
                    $tenant = $(if ($null -ne $cloud.S.VaultTenant) { $cloud.S.VaultTenant } else { $cloud.Id.PrincipalId })
                    $body['identity'] = [ordered]@{ type = $cloud.S.VaultIdentityType; principalId = $cloud.Id.PrincipalId; tenantId = $tenant }
                }
                $body
            } })
    $route.Add(@{ Method = 'GET'; Pattern = "/subscriptions/$sub`$"; Reply = {
                $cloud = $global:CoherenceCloud
                $body = [ordered]@{ id = "/subscriptions/$($cloud.Id.Sub)"; subscriptionId = $cloud.Id.Sub; state = 'Enabled' }
                if ($null -ne $cloud.S.SubscriptionTenant) { $body['tenantId'] = $cloud.S.SubscriptionTenant }
                $body
            } })
    $route.Add(@{ Method = 'GET'; Pattern = "/subscriptions/$sub/providers/Microsoft\.Compute/skus`$"; Reply = {
                $setting = $global:CoherenceCloud.S
                $restriction = $(if ($setting.SkuRestricted) { @(@{ type = 'Location'; reasonCode = 'NotAvailableForSubscription' }) } else { @() })
                @{ value = @(
                        @{ resourceType = 'disks'; name = 'Premium_LRS'; capabilities = @() }
                        @{ resourceType = 'virtualMachines'; name = $setting.SkuName; family = $setting.Family; capabilities = @(@{ name = 'MemoryGB'; value = '8' }, @{ name = 'vCPUs'; value = $setting.Vcpu }); restrictions = $restriction }
                    ) }
            } })
    $route.Add(@{ Method = 'GET'; Pattern = "/subscriptions/$sub/providers/Microsoft\.Compute/locations/$TwinRegion/usages`$"; Reply = {
                $setting = $global:CoherenceCloud.S
                @{ value = @(
                        @{ name = @{ value = 'cores' }; currentValue = $setting.UsageCurrent; limit = $setting.UsageLimit }
                        @{ name = @{ value = $setting.Family }; currentValue = $setting.FamilyCurrent; limit = $setting.FamilyLimit }
                    ) }
            } })
    if (-not $default.GroupMissing) { $route.Add(@{ Method = 'GET'; Pattern = "$group/providers/Microsoft\.Resources/tags/default`$"; Body = @{ properties = @{ tags = @{} } } }) }
    $route.Add(@{ Method = 'GET'; Pattern = "$([regex]::Escape($vnetId))`$"; Reply = {
                $cloud = $global:CoherenceCloud
                @{ id = $cloud.Id.Vnet; name = 'vnet-twin'; properties = @{ subnets = @(@($cloud.S.SubnetName) | ForEach-Object { @{ name = $_; id = "$($cloud.Id.Vnet)/subnets/$_" } }) } }
            } })
    # The roleDefinitions read answers the custom role of the fixture, or the list that a scenario sets (RoleList), or, from the read after RoleListLaterAfter reads on, another list
    # (RoleListLater: a role that changed after the pre-flights).
    $route.Add(@{ Method = 'GET'; Pattern = "$group/providers/Microsoft\.Authorization/roleDefinitions`$"; Reply = {
                $cloud = $global:CoherenceCloud
                $cloud.RoleRead = $cloud.RoleRead + 1
                if ($null -ne $cloud.S.RoleListLater -and $cloud.RoleRead -gt $cloud.S.RoleListLaterAfter) { return @{ value = @($cloud.S.RoleListLater) } }
                if ($null -ne $cloud.S.RoleList) { return @{ value = @($cloud.S.RoleList) } }
                if (-not $cloud.S.RoleDefined) { return @{ value = @() } }
                @{ value = @(@{ id = $cloud.Id.RoleId; name = '33333333-3333-3333-3333-333333333333'; properties = @{ roleName = $cloud.Id.RoleName; permissions = @(@{ actions = @('Microsoft.Compute/disks/read', 'Microsoft.Compute/disks/write'); notActions = @() }) } }) }
            } })
    # the source VM is read only when a test gives its body (a restore into another subscription asks for its disks); otherwise no route answers it
    if ($null -ne $default.SourceVmBody) {
        foreach ($name in $VmName) {
            $route.Add(@{ Method = 'GET'; Pattern = [regex]::Escape($vm[$name].Id) + '$'; Reply = { $global:CoherenceCloud.S.SourceVmBody } })
        }
    }
    $route.Add(@{ Method = 'GET'; Pattern = "$vault/backupJobs`$"; Reply = { @{ value = @($global:CoherenceCloud.Job | ForEach-Object { Get-CoherenceJobBody -Job $_ }) } } })
    $route.Add(@{ Method = 'GET'; Pattern = "$vault/backupJobs/[^/]+`$"; Reply = {
                param($call)
                $name = ($call.Path.Split('/'))[-1]
                $job = @($global:CoherenceCloud.Job | Where-Object { $_.Name -ceq $name })
                if ($job.Count -eq 0) { return @{ name = $name; properties = @{ status = 'Unknown' } } }
                Get-CoherenceJobBody -Job $job[0]
            } })
    $route.Add(@{ Method = 'PUT'; Pattern = "$group/providers/Microsoft\.(Compute/virtualMachines|Network/networkInterfaces|Storage/storageAccounts)/[A-Za-z0-9._-]+`$"; Reply = {
                param($call)
                Register-CoherenceResource -Path $call.Path -Body $call.Body
            } })
    $route.Add(@{ Method = 'PATCH'; Pattern = "$group/providers/Microsoft\.(Compute|Network|Storage)/[A-Za-z]+/[A-Za-z0-9._-]+`$"; Reply = {
                param($call)
                if ($global:CoherenceCloud.Resource.ContainsKey($call.Path.ToLowerInvariant())) { Update-CoherenceTag -Path $call.Path -Tag $call.Body['tags'] }
                @{ id = $call.Path }
            } })
    $route.Add(@{ Method = 'GET'; Pattern = "$group/providers/Microsoft\.Compute/disks`$"; Reply = {
                $cloud = $global:CoherenceCloud
                @{ value = @($cloud.Resource.Keys | Where-Object { $_ -match '/microsoft\.compute/disks/' } | ForEach-Object { $cloud.Resource[$_] }) }
            } })
    # the list of the virtual machines of the twin group, which the warm-shell module reads to find a pre-staged shell: the machines that the call itself made are in it
    $route.Add(@{ Method = 'GET'; Pattern = "$group/providers/Microsoft\.Compute/virtualMachines`$"; Reply = {
                $cloud = $global:CoherenceCloud
                @{ value = @($cloud.Resource.Keys | Where-Object { $_ -match '/microsoft\.compute/virtualmachines/' } | ForEach-Object { $cloud.Resource[$_] }) }
            } })
    $route.Add(@{ Method = 'PUT'; Pattern = "$group/providers/Microsoft\.Authorization/roleAssignments/[^/]+`$"; Reply = {
                param($call)
                Register-CoherenceResource -Path $call.Path -Body $call.Body
            } })
    $route.Add(@{ Method = 'DELETE'; Pattern = "$group/providers/.*`$"; Reply = {
                param($call)
                $global:CoherenceCloud.Deleted.Add($call.Path)
                Unregister-CoherenceResource -Path $call.Path
                $null
            } })
    [void](Set-AzRestRoutes -State $az -Route $route.ToArray())
    # A restore request that is throttled answers 429 as many times as the setting says for that VM, and the call is still recorded: the az of the fake is wrapped, the throttled
    # request goes through the fake with a route that fails it, and the route is taken out again. (The fake has no route that fails a number of times.) The same wrapper throttles
    # the read of the job of a VM, a poll that follows the request, as many times as PollThrottle says.
    if ($default.Throttle.Count -gt 0 -or $default.PollThrottle.Count -gt 0) {
        $cloud.Handle = $az.Handle
        $cloud.NewRoute = (Get-Command -Name New-AzRestRoute -CommandType Function).ScriptBlock
        Mock az -ModuleName ScanEngine.Common -MockWith {
            $arguments = @($args | ForEach-Object { "$_" })
            $inner = $global:CoherenceCloud
            $verb = ''
            $url = ''
            for ($at = 0; $at -lt $arguments.Count - 1; $at++) {
                if ($arguments[$at] -ceq '--method') { $verb = $arguments[$at + 1].ToUpperInvariant() }
                elseif ($arguments[$at] -ceq '--url') { $url = $arguments[$at + 1] }
            }
            $target = $url.Split('?')[0]
            $hit = $null
            if ($verb -ceq 'POST' -and $target -match '/recoveryPoints/[^/]+/restore$') {
                $hit = @($inner.Vm.Keys | Where-Object { $target.StartsWith($inner.Vm[$_].ItemPath, [System.StringComparison]::OrdinalIgnoreCase) })[0]
            }
            if ($null -ne $hit -and $inner.S.Throttle.ContainsKey($hit) -and [int]$inner.S.Throttle[$hit] -gt 0) {
                $inner.S.Throttle[$hit] = [int]$inner.S.Throttle[$hit] - 1
                $inner.Throttled[$hit] = 1 + $(if ($inner.Throttled.ContainsKey($hit)) { [int]$inner.Throttled[$hit] } else { 0 })
                $fresh = & $inner.NewRoute -Entry @{ Method = 'POST'; Pattern = [regex]::Escape($target) + '$'; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
                $inner.Az.Routes.Insert(0, $fresh)
                try { return (& $inner.Handle $inner.Az $arguments) }
                finally { [void]$inner.Az.Routes.Remove($fresh) }
            }
            if ($verb -ceq 'GET' -and $target -match '/backupJobs/[^/]+$') {
                $jobName = ($target.Split('/'))[-1]
                $jobRow = @($inner.Job | Where-Object { $_.Name -ceq $jobName })
                $polled = $(if ($jobRow.Count -gt 0) { $jobRow[0].Entity } else { $null })
                if ($null -ne $polled -and $inner.S.PollThrottle.ContainsKey($polled) -and [int]$inner.S.PollThrottle[$polled] -gt 0) {
                    $inner.S.PollThrottle[$polled] = [int]$inner.S.PollThrottle[$polled] - 1
                    $inner.PollThrottled[$polled] = 1 + $(if ($inner.PollThrottled.ContainsKey($polled)) { [int]$inner.PollThrottled[$polled] } else { 0 })
                    $fresh = & $inner.NewRoute -Entry @{ Method = 'GET'; Pattern = [regex]::Escape($target) + '$'; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
                    $inner.Az.Routes.Insert(0, $fresh)
                    try { return (& $inner.Handle $inner.Az $arguments) }
                    finally { [void]$inner.Az.Routes.Remove($fresh) }
                }
            }
            & $inner.Handle $inner.Az $arguments
        }
    }
    [pscustomobject]@{
        Context = $context
        Az      = $az
        Cloud   = $cloud
        Vm      = $vm
    }
}

function Get-CoherenceVmOption {
    param([Parameter(Mandatory)][pscustomobject]$World, [string]$Name = '', [hashtable]$Override = @{})
    $first = $(if ($Name.Length -gt 0) { $Name } else { @($World.Vm.Keys)[0] })
    $set = @{ sourceVmId = $World.Vm[$first].Id; vaultId = $World.Cloud.Id.Vault; stagingProfile = 'shared-key'; restoreIdentity = 'caller' }
    foreach ($key in $Override.Keys) {
        if ($null -eq $Override[$key]) { [void]$set.Remove($key) }
        else { $set[$key] = $Override[$key] }
    }
    $set
}

# One call of the provider script over the world: what it wrote and the error that it raised. The working folder is TestDrive, so that nothing is written into the repository.
function Invoke-CoherenceVmProvider {
    param([Parameter(Mandatory)][string]$ProviderPath, [Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][hashtable]$Option, [switch]$Preflight)
    Push-Location $TestDrive
    try {
        $arguments = @{ Context = $Context; Options = $Option }
        if ($Preflight) { $arguments['Preflight'] = $true }
        [pscustomobject]@{ Output = @(& $ProviderPath @arguments); Error = $null }
    }
    catch { [pscustomobject]@{ Output = @(); Error = $_ } }
    finally { Pop-Location }
}

function Remove-CoherenceVmWorld {
    Remove-Variable -Name CoherenceCloud -Scope Global -ErrorAction SilentlyContinue
}
