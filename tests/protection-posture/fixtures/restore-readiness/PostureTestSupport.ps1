# Helpers of the restore-readiness and air-gap-pattern tests: the synthetic data, the double of New-PostureFinding and a fake az.
# Dot-source it from a BeforeAll block. It defines functions only: nothing runs and nothing is kept when it is loaded, and it holds no Mock (a Mock
# is made in the block of the test that needs it). Every id, name and subscription in the data is made up; the all-zero subscription ids are the
# synthetic ids of this repository's tests and none is real.
#
#   Get-PostureTestSubscription    the five named subscription ids
#   New-PostureTestResourceId      the ARM id of a vault, an item, a storage account
#   ConvertTo-PostureTestVault     one row of vaults.json as the vault of PIF-1 (Get-VaultFacts)
#   Get-PostureTestBaseline        the baseline as Read-PostureBaseline returns it, read from the real forge-protection-baseline.json: severity, title and remediation of each check
#   New-PostureFindingDouble       what New-PostureFinding does for the modules: severity, title (the title of the check with the detail, cut at 80 characters, in brackets) and
#                                  remediation from the baseline, -Preview caps at medium
#   Get-PostureTestTitle           the title that New-PostureFinding gives a check and a detail (the tests expect it exactly)
#   Install-PostureFakeAz / Uninstall-PostureFakeAz   a global az that records every call and answers from a handler, and gives back what was there before
#   New-PostureGraphReply, New-PostureRestReply, New-PostureFailReply   the answers of the handler, as the text that az rest prints
#   ConvertTo-PostureGraphVaultRow, New-PostureProxyReply, New-PostureSubscriptionReply, Add-PostureRealVault, New-PostureRealRouter   what the REAL Get-VaultFacts reads (the
#                                  Resource Graph row of a vault, its Resource Guard proxy list, the subscriptions of the caller), for the tests that run a module against the real library

function Get-PostureTestSubscription {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    @{
        vault    = '00000000-0000-0000-0000-000000000005'
        workload = '00000000-0000-0000-0000-00000000000b'
        twin     = '00000000-0000-0000-0000-00000000000c'
        guard    = '00000000-0000-0000-0000-00000000000d'
        other    = '00000000-0000-0000-0000-00000000000e'
    }
}

function New-PostureTestResourceId {
    <#
    .SYNOPSIS
        The ARM id of a made-up resource: a Recovery Services vault (rsv), a Backup vault (bvault), a protected VM item (item), a virtual machine (vm),
        a storage account (storage) or a Resource Guard (guard), in the spelling that Azure Resource Manager uses.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateSet('rsv', 'bvault', 'item', 'vm', 'storage', 'guard', IgnoreCase = $false)][string]$Kind,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Subscription,
        [string]$ResourceGroup = 'rg-posture-example',
        [string]$VaultName = ''
    )

    $root = "/subscriptions/$Subscription/resourceGroups/$ResourceGroup/providers"
    switch ($Kind) {
        'rsv' { "$root/Microsoft.RecoveryServices/vaults/$Name" }
        'bvault' { "$root/Microsoft.DataProtection/backupVaults/$Name" }
        'item' { "$root/Microsoft.RecoveryServices/vaults/$VaultName/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;rg-source-example;$Name/protectedItems/VM;iaasvmcontainerv2;rg-source-example;$Name" }
        'vm' { "$root/Microsoft.Compute/virtualMachines/$Name" }
        'storage' { "$root/Microsoft.Storage/storageAccounts/$Name" }
        'guard' { "$root/Microsoft.DataProtection/resourceGuards/$Name" }
    }
}

function ConvertTo-PostureTestVault {
    <#
    .SYNOPSIS
        One row of vaults.json as a vault of PIF-1: {id, name, type, location, subscriptionId, facts, readErrors}.
    .PARAMETER Location
        Replaces the location of the row (a test that needs the same vault in another region).
    .PARAMETER ReadError
        The read errors of the vault (a denied read is the token rbac).
    .PARAMETER SubscriptionName
        Replaces the subscription of the row, by the name that Get-PostureTestSubscription uses.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Row,
        [string]$Location,
        [string[]]$ReadError = @(),
        [string]$SubscriptionName
    )

    $subscriptions = Get-PostureTestSubscription
    $subscriptionKey = if ($PSBoundParameters.ContainsKey('SubscriptionName')) { $SubscriptionName } else { [string]$Row.subscription }
    $subscription = $subscriptions[$subscriptionKey]
    $kind = if ([string]::Equals([string]$Row.type, 'Microsoft.DataProtection/backupVaults', [System.StringComparison]::Ordinal)) { 'bvault' } else { 'rsv' }
    $facts = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Row.facts -Depth 10 -Compress)
    [pscustomobject]@{
        id             = New-PostureTestResourceId -Kind $kind -Name ([string]$Row.name) -Subscription $subscription
        name           = [string]$Row.name
        type           = [string]$Row.type
        location       = $(if ($PSBoundParameters.ContainsKey('Location')) { $Location } else { [string]$Row.location })
        subscriptionId = $subscription
        facts          = $facts
        readErrors     = @($ReadError)
    }
}

function Get-PostureTestBaseline {
    <#
    .SYNOPSIS
        A baseline as Read-PostureBaseline returns it (PIF-2): {id, version, checks}, each check id with its severity, title and remediation, read from the real
        file src/manifests/catalog/posture-baselines/forge-protection-baseline.json (the double of New-PostureFinding and the tests take what they expect from it).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $path = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', '..', 'src', 'manifests', 'catalog', 'posture-baselines', 'forge-protection-baseline.json'))
    $tree = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path))
    $checks = @{}
    foreach ($property in $tree.checks.PSObject.Properties) {
        $checks[$property.Name] = [pscustomobject]@{ severity = [string]$property.Value.severity; title = [string]$property.Value.title; remediation = [string]$property.Value.remediation }
    }
    [pscustomobject]@{ id = [string]$tree.id; version = [string]$tree.version; checks = $checks }
}

function Get-PostureTestTitle {
    <#
    .SYNOPSIS
        The title that New-PostureFinding gives a finding: the title of the check in the baseline and, when there is a detail, the detail in brackets.
    .DESCRIPTION
        The detail is read as the real function reads it: the control characters and the white space folded to single spaces, the text trimmed and cut at 80
        characters (a detail is the variant of a check, not a sentence).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Baseline, [Parameter(Mandatory)][string]$Check, [string]$Detail)

    $detailText = [regex]::Replace([string]$Detail, '[\x00-\x20\x7F]+', ' ').Trim()
    if ($detailText.Length -gt 80) { $detailText = $detailText.Substring(0, 80) }
    $title = [string]$Baseline.checks[$Check].title
    if ($detailText.Length -gt 0) { $title = $title + ' (' + $detailText + ')' }
    $title
}

function New-PostureFindingDouble {
    <#
    .SYNOPSIS
        What the real New-PostureFinding does for a module (PIF-3), as far as the two modules depend on it: a stage-result finding whose severity and remediation come
        from the baseline, whose title is the title of the check with the detail in brackets (Get-PostureTestTitle), whose resourceRef is the id of the object it
        is given and whose category is recovery for restore-readiness and posture for air-gap-pattern. -Preview caps the severity at medium.
    .DESCRIPTION
        The checks of the two modules have no severityByDetail, so the detail never picks a severity. A test with the real function (the Describe at the end of
        each test file) keeps this double equal to it.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][pscustomobject]$Vault,
        [Parameter(Mandatory)][pscustomobject]$Baseline,
        [switch]$Preview,
        [string]$Detail
    )

    $entry = $Baseline.checks[$Check]
    if ($null -eq $entry) { throw "the baseline of the test holds no check '$Check'" }
    $severity = [string]$entry.severity
    if ($Preview -and $severity -cin @('critical', 'high')) { $severity = 'medium' }
    $module = $Check.Split('.')[0]
    $category = if ([string]::Equals($module, 'restore-readiness', [System.StringComparison]::Ordinal)) { 'recovery' } else { 'posture' }
    $finding = [ordered]@{ id = $Check; severity = $severity; category = $category; title = (Get-PostureTestTitle -Baseline $Baseline -Check $Check -Detail $Detail) }
    if ($Vault.id -is [string] -and [regex]::IsMatch($Vault.id, '\A[\x21-\x7E]{1,512}\z')) { $finding['resourceRef'] = $Vault.id }
    $finding['remediation'] = [string]$entry.remediation
    [pscustomobject]$finding
}

function New-PostureGraphReply {
    <# The text that az rest prints for a Resource Graph query that returned these rows (resultTruncated is the string false or true, as the service writes it). #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowEmptyCollection()][object[]]$Row = @(), [switch]$Truncated)

    $body = [ordered]@{ count = @($Row).Count; data = @($Row); totalRecords = @($Row).Count; resultTruncated = $(if ($Truncated) { 'true' } else { 'false' }) }
    @{ ExitCode = 0; Output = @((ConvertTo-Json -InputObject $body -Depth 30 -Compress)) }
}

function New-PostureRestReply {
    <# The text that az rest prints for an ARM answer. #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][object]$Body)

    @{ ExitCode = 0; Output = @((ConvertTo-Json -InputObject $Body -Depth 30 -Compress)) }
}

function New-PostureFailReply {
    <# The text that az rest prints for a failed call: the phrase of the HTTP status and the error code, and the exit code 1. #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$Phrase = 'Forbidden', [string]$Code = 'AuthorizationFailed')

    @{ ExitCode = 1; Output = @(('ERROR: {0}({{"error":{{"code":"{1}"}}}})' -f $Phrase, $Code)) }
}

function ConvertTo-PostureGraphVaultRow {
    <#
    .SYNOPSIS
        A vault of PIF-1 (ConvertTo-PostureTestVault) as the Resource Graph row that the real Get-VaultFacts reads it from: id, name, type, location, subscriptionId and
        the properties that hold the redundancy, Cross Region Restore and Cross Subscription Restore (the paths of a Recovery Services vault and of a Backup vault).
    .DESCRIPTION
        A fact that is not a documented word, or that the vault does not carry, is left out of the row, which the reader maps to Unknown.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Vault)

    $word = {
        param([string]$Name, [string[]]$Allowed)
        $property = $Vault.facts.PSObject.Properties[$Name]
        if ($null -ne $property -and $property.Value -is [string] -and $Allowed -ccontains $property.Value) { $property.Value } else { $null }
    }
    $redundancy = & $word 'redundancy' @('GeoRedundant', 'LocallyRedundant', 'ZoneRedundant')
    $crossRegion = & $word 'crossRegionRestore' @('Enabled', 'Disabled')
    $crossSubscription = & $word 'crossSubscriptionRestore' @('Enabled', 'Disabled', 'PermanentlyDisabled')
    $properties = [ordered]@{ provisioningState = 'Succeeded' }
    if ([string]::Equals([string]$Vault.type, 'Microsoft.DataProtection/backupVaults', [System.StringComparison]::Ordinal)) {
        if ($null -ne $redundancy) { $properties['storageSettings'] = @([ordered]@{ datastoreType = 'VaultStore'; type = $redundancy }) }
        $feature = [ordered]@{}
        if ($null -ne $crossRegion) { $feature['crossRegionRestoreSettings'] = [ordered]@{ state = $crossRegion } }
        if ($null -ne $crossSubscription) { $feature['crossSubscriptionRestoreSettings'] = [ordered]@{ state = $crossSubscription } }
        $properties['featureSettings'] = $feature
    }
    else {
        $settings = [ordered]@{}
        if ($null -ne $redundancy) { $settings['standardTierStorageRedundancy'] = $redundancy }
        if ($null -ne $crossRegion) { $settings['crossRegionRestore'] = $crossRegion }
        $properties['redundancySettings'] = $settings
        if ($null -ne $crossSubscription) { $properties['restoreSettings'] = [ordered]@{ crossSubscriptionRestoreSettings = [ordered]@{ crossSubscriptionRestoreState = $crossSubscription } } }
    }
    [pscustomobject][ordered]@{
        id             = $Vault.id
        name           = $Vault.name
        type           = ([string]$Vault.type).ToLowerInvariant()
        location       = $Vault.location
        subscriptionId = $Vault.subscriptionId
        properties     = [pscustomobject]$properties
    }
}

function New-PostureProxyReply {
    <#
    .SYNOPSIS
        The text that az rest prints for the Resource Guard proxy list of a vault, from its resourceGuard fact: no proxy for a vault that has no guard, and a proxy whose guard
        lies in the subscription of the vault (same-subscription), in a subscription of the caller (different-subscription) or in one that the caller cannot list
        (different-tenant-inferred).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][pscustomobject]$Vault)

    $guard = $Vault.facts.PSObject.Properties['resourceGuard']
    $state = if ($null -ne $guard) { [string]$guard.Value.state } else { 'None' }
    if (-not [string]::Equals($state, 'Enabled', [System.StringComparison]::Ordinal)) { return (New-PostureRestReply -Body ([ordered]@{ value = @() })) }
    $subscriptions = Get-PostureTestSubscription
    $guardSubscription = switch -CaseSensitive ([string]$guard.Value.isolation) {
        'same-subscription' { $Vault.subscriptionId }
        'different-subscription' { $subscriptions['guard'] }
        'different-tenant-inferred' { $subscriptions['other'] }
        default { $null }
    }
    $proxy = [ordered]@{ id = "$($Vault.id)/backupResourceGuardProxies/VaultProxy"; name = 'VaultProxy'; properties = [ordered]@{} }
    if ($null -ne $guardSubscription) { $proxy.properties['resourceGuardResourceId'] = New-PostureTestResourceId -Kind guard -Name 'rg-example' -Subscription $guardSubscription -ResourceGroup 'rg-guard-example' }
    New-PostureRestReply -Body ([ordered]@{ value = @($proxy) })
}

function New-PostureSubscriptionReply {
    <# The text that az rest prints for the subscriptions that the caller can list: the vault, workload, twin and guard subscriptions, and not the other one. #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $subscriptions = Get-PostureTestSubscription
    $list = @(foreach ($name in @('vault', 'workload', 'twin', 'guard')) { [ordered]@{ subscriptionId = $subscriptions[$name]; displayName = "example $name"; state = 'Enabled' } })
    New-PostureRestReply -Body ([ordered]@{ value = $list })
}

function Add-PostureRealVault {
    <#
    .SYNOPSIS
        Puts a vault of the test world where the real Get-VaultFacts reads it: the Resource Graph row (and the reply of the vault list that holds every row so far) and its
        Resource Guard proxy list. World is the hashtable of the test (VaultRow, VaultListReply, ProxyReply).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$World, [Parameter(Mandatory)][pscustomobject]$Vault)

    $World.VaultRow.Add((ConvertTo-PostureGraphVaultRow -Vault $Vault))
    $World.ProxyReply[$Vault.id] = New-PostureProxyReply -Vault $Vault
    $World.VaultListReply = New-PostureGraphReply -Row $World.VaultRow.ToArray()
}

function New-PostureRealRouter {
    <#
    .SYNOPSIS
        A script block for the handler of the fake az that answers the calls of the real Get-VaultFacts from the world of the test: the Resource Graph query of the vaults
        (World.VaultListReply), the one of the backup policies (no row), the Resource Guard proxy list of a vault (World.ProxyReply by the id of the vault) and the subscription
        list (World.SubscriptionReply). It returns $null for every other call, which the handler of the test file answers.
    .DESCRIPTION
        The script block is a closure over the world and holds no call of a function of the test, because code that the fake az runs cannot see the functions of the test.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param([Parameter(Mandatory)][hashtable]$World)

    $realWorld = $World
    $noPolicy = New-PostureGraphReply -Row @()
    ({
            param($call)
            $graphUrl = 'https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01'
            if ([string]::Equals($call.Method, 'POST', [System.StringComparison]::Ordinal) -and [string]::Equals($call.Url, $graphUrl, [System.StringComparison]::Ordinal)) {
                $query = [string](ConvertFrom-Json -InputObject $call.Body).query
                if ([regex]::IsMatch($query, '\A\s*resources\b')) { return $realWorld.VaultListReply }
                if ($query.IndexOf('backuppolicies', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $noPolicy }
                return $null
            }
            if ([string]::Equals($call.Method, 'GET', [System.StringComparison]::Ordinal)) {
                $proxy = [regex]::Match($call.Url, '\Ahttps://management\.azure\.com(?<id>/subscriptions/[^?]+)/backupResourceGuardProxies\?api-version=[0-9a-z.-]+\z')
                if ($proxy.Success) { return $realWorld.ProxyReply[$proxy.Groups['id'].Value] }
                if ([string]::Equals($call.Url, 'https://management.azure.com/subscriptions?api-version=2022-12-01', [System.StringComparison]::Ordinal)) { return $realWorld.SubscriptionReply }
            }
            $null
        }.GetNewClosure())
}

function Install-PostureFakeAz {
    <#
    .SYNOPSIS
        Defines a global az function that records every call in State.Calls and answers through State.Handler, and returns what Uninstall-PostureFakeAz
        needs to put things back: the text of the function that was there before (or $null) and LASTEXITCODE.
    .DESCRIPTION
        The fake is as strict as the real one behind the Windows shim: an argument that holds a character that cmd.exe reads as syntax is a violation. A call
        is {Method, Url, Body (the text of the --body file, read while the call runs), Arguments}. State.Handler is a script block that takes the call and
        returns {ExitCode, Output}; a handler that has no answer returns $null, which is recorded in State.Unanswered and answered with a 404.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$State)

    $fake = $State
    $existing = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1
    $before = if ($null -ne $existing) { [string]$existing.Definition } else { $null }
    $exitVariable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    $savedExit = [pscustomobject]@{ Defined = ($null -ne $exitVariable); Value = $(if ($null -ne $exitVariable) { $exitVariable.Value } else { $null }) }
    $body = {
        $arguments = @($args | ForEach-Object { [string]$_ })
        $call = [ordered]@{ Method = ''; Url = ''; Body = $null; Arguments = $arguments }
        for ($index = 0; $index -lt $arguments.Count; $index++) {
            $argument = $arguments[$index]
            if ($argument.StartsWith('@', [System.StringComparison]::Ordinal)) { continue }
            if ($argument -match '[&%^|<>()"\r\n]') { $fake.Violations.Add('an argument holds a character that cmd.exe reads as syntax') }
            if ([string]::Equals($argument, '--method', [System.StringComparison]::Ordinal) -and $index + 1 -lt $arguments.Count) { $call.Method = $arguments[$index + 1].ToUpperInvariant() }
            if ([string]::Equals($argument, '--url', [System.StringComparison]::Ordinal) -and $index + 1 -lt $arguments.Count) { $call.Url = $arguments[$index + 1] }
            if ([string]::Equals($argument, '--body', [System.StringComparison]::Ordinal) -and $index + 1 -lt $arguments.Count -and $arguments[$index + 1].StartsWith('@', [System.StringComparison]::Ordinal)) {
                $call.Body = [System.IO.File]::ReadAllText($arguments[$index + 1].Substring(1))
            }
        }
        $record = [pscustomobject]$call
        $fake.Calls.Add($record)
        $reply = & $fake.Handler $record
        if ($null -eq $reply) {
            $fake.Unanswered.Add("$($record.Method) $($record.Url)")
            $reply = @{ ExitCode = 1; Output = @('ERROR: Not Found({"error":{"code":"ResourceNotFound"}})') }
        }
        Set-Variable -Scope Global -Name LASTEXITCODE -Value $reply.ExitCode
        $reply.Output
    }
    Set-Item -LiteralPath 'Function:\global:az' -Value ($body.GetNewClosure())
    [pscustomobject]@{ Before = $before; SavedExit = $savedExit }
}

function Uninstall-PostureFakeAz {
    <# Removes the fake with the plain path (Function:\global:az removes nothing), puts back the function that was there before from its text, and gives LASTEXITCODE back. #>
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][pscustomobject]$Saved)

    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    if ($null -ne $Saved.Before) { . ([scriptblock]::Create("function global:az {`n$($Saved.Before)`n}")) }
    if ($Saved.SavedExit.Defined) { Set-Variable -Scope Global -Name LASTEXITCODE -Value $Saved.SavedExit.Value }
    else { Remove-Variable -Scope Global -Name LASTEXITCODE -ErrorAction SilentlyContinue }
}
