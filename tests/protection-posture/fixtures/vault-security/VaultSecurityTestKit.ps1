#Requires -Version 7.4

# The shared kit of the five vault security module tests: VaultImmutability, VaultResourceGuard, VaultSoftDelete, VaultNetwork
# and VaultCmk (tests/unit/protection-posture). Each test file dot-sources it in its BeforeAll, after tests/protection-posture/_common.ps1 and after the stubs are installed.
# It defines functions only and changes nothing when it is loaded.
#
#   Read-VaultSecurityFixture / Copy-VaultSecurityValue         a fixture of this folder as an object, and a deep copy of a value
#   Set-VaultFact / Set-VaultMember                             one fact of a vault, or one member of the vault itself (its type), set or removed
#   New-VaultSecurityFacts                                      the answer of Get-VaultFacts for a fixture with the changes of one case (a fact value, a member
#                                                               that is removed, a read error, more vaults)
#   New-VaultSecurityRealFacts                                  the REAL answer of Get-VaultFacts over the fixtures (the reads go through a
#                                                               mock of az, so nothing leaves the machine)
#   New-VaultSecurityBaseline                                   the answer of Read-PostureBaseline: the shipped baseline as the REAL reader returns it, with the
#                                                               changes of one case (a check that is removed, a member, a variant, a setting)
#   Get-VaultSecurityAnswer                                     a synthetic answer of one of the two Azure reads that some modules make (answers.json)
#   Get-VaultSecurityMemberPath / Get-VaultSecurityRegistryDifference
#                                                               the shape of a facts document (member paths), and the differences between the registry as data
#                                                               (baseline-registry.json) and the shipped baseline
#   Resolve-VaultSecurityOverride                               a test double of PIF-4 that keeps its contract (the real function is used when a case asks for it)
#   Import-VaultSecurityRealLibrary / Get-VaultSecurityRealCommand
#                                                               the real libraries (VaultFacts, ProtectionPosture) and one function of them by module
#                                                               and name, whatever a stub or a double of the same name is
#   Test-VaultSecurityArtifact                                  the verdict of the real schema posture-module-artifact.schema.json on an artifact text
#   New-VaultSecurityContext / New-VaultSecurityManifest        a stage context, built by New-StageContext as the stage-module framework kit builds it, and a manifest
#   New-VaultSecurityTestState / Reset-VaultSecurityTestState   the state of a test file, kept in $script:VaultTest (see New-VaultSecurityTestState)
#   Register-VaultSecurityMock                                  the six doubles of a test file: New-PostureFinding is a recording pass-through to the real function
#   Invoke-VaultSecurityCase / Invoke-VaultModulePreflight      one run of a module script for a case, and its -Preflight
#   Invoke-VaultModuleInChild                                   a run in a fresh pwsh with planted libraries (the import of the real libraries)
#   Remove-VaultSecurityOwnModule                               module hygiene: the libraries that the file loaded itself are removed again

$script:VaultSecurityRoot = $PSScriptRoot
$script:VaultSecurityRealBaseline = $null
$script:VaultSecurityArtifactSchema = $null

function Read-VaultSecurityFixture {
    <#
    .SYNOPSIS
        A fixture of tests/protection-posture/fixtures/vault-security as an object. Every call reads the file again, so a case can change what it gets.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Name)

    ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:VaultSecurityRoot $Name))) -Depth 30
}

function Copy-VaultSecurityValue {
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    , (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 30) -Depth 30)
}

function Set-VaultFact {
    <#
    .SYNOPSIS
        Sets (or removes) one fact of a vault of a facts document, by a dotted path under facts: 'immutability.state', 'publicAccess'.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Vault,
        [Parameter(Mandatory)][string]$Path,
        [AllowNull()][object]$Value,
        [switch]$Remove
    )

    $segments = $Path.Split('.')
    $node = $Vault.facts
    for ($index = 0; $index -lt $segments.Count - 1; $index++) { $node = $node.PSObject.Properties[$segments[$index]].Value }
    $leaf = $segments[$segments.Count - 1]
    if ($Remove) { [void]$node.PSObject.Properties.Remove($leaf); return }
    if ($null -ne $node.PSObject.Properties[$leaf]) { $node.PSObject.Properties[$leaf].Value = $Value }
    else { Add-Member -InputObject $node -NotePropertyName $leaf -NotePropertyValue $Value }
}

function Set-VaultMember {
    <#
    .SYNOPSIS
        Sets (or removes) one member of a vault of a facts document itself (id, type, location), not one of its facts: the type of a vault that is none of the documented two.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Vault,
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][object]$Value,
        [switch]$Remove
    )

    if ($Remove) { [void]$Vault.PSObject.Properties.Remove($Name); return }
    if ($null -ne $Vault.PSObject.Properties[$Name]) { $Vault.PSObject.Properties[$Name].Value = $Value }
    else { Add-Member -InputObject $Vault -NotePropertyName $Name -NotePropertyValue $Value }
}

function New-VaultSecurityFacts {
    <#
    .SYNOPSIS
        The answer of Get-VaultFacts for a fixture, with the changes of one case.

    .PARAMETER Name
        facts-recovery-services.json (a Recovery Services vault) or facts-backup-vault-synthetic.json (a Backup vault).

    .PARAMETER Change
        Dotted path under facts, new value: @{ 'immutability.state' = 'Locked' }.

    .PARAMETER Remove
        Dotted paths of members that are removed (a member that the read did not return).

    .PARAMETER ReadError
        The readErrors of the first vault (strings such as 'rbac').

    .PARAMETER Count
        The number of vaults: the first one is copied, and each copy gets another name and id.

    .PARAMETER Coverage
        The coverage of the answer, replacing the one of the fixture ($null keeps it).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$Name = 'facts-recovery-services.json',
        [hashtable]$Change = @{},
        [string[]]$Remove = @(),
        [object[]]$ReadError = @(),
        [int]$Count = 1,
        [AllowNull()][object]$Coverage = $null
    )

    $document = Read-VaultSecurityFixture -Name $Name
    $first = $document.vaults[0]
    foreach ($path in $Change.Keys) { Set-VaultFact -Vault $first -Path ([string]$path) -Value $Change[$path] }
    foreach ($path in $Remove) { Set-VaultFact -Vault $first -Path $path -Remove }
    if ($ReadError.Count -gt 0) { $first.readErrors = [object[]]$ReadError }
    if ($Count -gt 1) {
        $vaults = [System.Collections.Generic.List[object]]::new()
        $vaults.Add($first)
        for ($index = 2; $index -le $Count; $index++) {
            $copy = Copy-VaultSecurityValue -Value $first
            $suffix = '{0:D2}' -f $index
            $copy.name = $first.name.Replace('-01', "-$suffix")
            $copy.id = $first.id.Replace('-01', "-$suffix")
            $vaults.Add($copy)
        }
        $document.vaults = $vaults.ToArray()
    }
    if ($null -ne $Coverage) { $document.coverage = $Coverage }
    $document
}

function New-VaultSecurityBaseline {
    <#
    .SYNOPSIS
        The answer of Read-PostureBaseline: the shipped baseline (src/manifests/catalog/posture-baselines/forge-protection-baseline.json) as the REAL reader returns it
        ({ id, version, settings, checks }, a title on every entry, a case-insensitive dictionary for severityByDetail), copied, with the changes of one case.

    .PARAMETER AsObject
        Hold the checks in a custom object and not in a dictionary (the two shapes that a module has to read).

    .PARAMETER Without
        Check ids that the baseline does not list.

    .PARAMETER Set
        Check id, member, value: @{ 'vault-soft-delete.retention' = @{ severity = 'high' } }. The member severityByDetail takes a table of variants that is merged
        into the dictionary of the check (a value of $null removes the dictionary): @{ 'vault-soft-delete.state' = @{ severityByDetail = @{ Off = 'critical' } } }.

    .PARAMETER Setting
        Members of settings: @{ minimumSoftDeleteRetentionDays = 30; requireCustomerManagedKey = $true }.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [switch]$AsObject,
        [string[]]$Without = @(),
        [hashtable]$Set = @{},
        [hashtable]$Setting = @{}
    )

    $source = Get-VaultSecurityRealBaseline
    $checks = [ordered]@{}
    foreach ($name in $source.checks.Keys) {
        if ($name -in $Without) { continue }
        $entry = $source.checks[$name]
        $copy = [ordered]@{ severity = [string]$entry.severity; title = [string]$entry.title; remediation = [string]$entry.remediation }
        $variant = $entry.PSObject.Properties['severityByDetail']
        if ($null -ne $variant) {
            $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($word in $variant.Value.Keys) { $map[[string]$word] = [string]$variant.Value[$word] }
            $copy['severityByDetail'] = $map
        }
        $checks[[string]$name] = [pscustomobject]$copy
    }
    foreach ($checkId in $Set.Keys) {
        if (-not $checks.Contains([string]$checkId)) { throw "the baseline of the kit has no check $checkId to change" }
        $entry = $checks[[string]$checkId]
        foreach ($member in $Set[$checkId].Keys) {
            $value = $Set[$checkId][$member]
            if ([string]$member -ceq 'severityByDetail') {
                if ($null -eq $value) { [void]$entry.PSObject.Properties.Remove('severityByDetail'); continue }
                if ($null -eq $entry.PSObject.Properties['severityByDetail']) {
                    Add-Member -InputObject $entry -NotePropertyName 'severityByDetail' -NotePropertyValue ([System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase))
                }
                foreach ($word in $value.Keys) { $entry.severityByDetail[[string]$word] = [string]$value[$word] }
                continue
            }
            if ($null -ne $entry.PSObject.Properties[[string]$member]) { $entry.PSObject.Properties[[string]$member].Value = $value }
            else { Add-Member -InputObject $entry -NotePropertyName ([string]$member) -NotePropertyValue $value }
        }
    }
    $settings = [ordered]@{
        minimumSoftDeleteRetentionDays = $source.settings.minimumSoftDeleteRetentionDays
        requireCustomerManagedKey      = $source.settings.requireCustomerManagedKey
    }
    foreach ($member in $Setting.Keys) { $settings[[string]$member] = $Setting[$member] }
    [pscustomobject][ordered]@{
        id       = $source.id
        version  = $source.version
        settings = [pscustomobject]$settings
        checks   = $(if ($AsObject) { [pscustomobject]$checks } else { $checks })
    }
}

function Import-VaultSecurityRealLibrary {
    <#
    .SYNOPSIS
        Imports the real libraries that the tests use as they are (VaultFacts and ProtectionPosture), plainly: a module that is loaded already stays, and a
        forced import would discard a mock.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$RepoRoot)

    $folder = Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    foreach ($name in 'VaultFacts', 'ProtectionPosture') { Import-Module (Join-Path $folder "$name.psm1") }
}

function Get-VaultSecurityRealCommand {
    <#
    .SYNOPSIS
        One function of a real library, found by module and name: the stub that Install-PostureStubs defines and the double that Register-VaultSecurityMock mocks
        carry the same name, and neither is the answer.
    #>
    [CmdletBinding()]
    [OutputType([System.Management.Automation.CommandInfo])]
    param(
        [Parameter(Mandatory)][ValidateSet('VaultFacts', 'ProtectionPosture')][string]$Module,
        [Parameter(Mandatory)][string]$Name
    )

    $loaded = @(Get-Module -Name $Module)
    if ($loaded.Count -eq 0) { throw "the real library $Module is not loaded: call Import-VaultSecurityRealLibrary in the BeforeAll of the test file" }
    $command = $loaded[0].ExportedFunctions[$Name]
    if ($null -eq $command) { throw "the real library $Module does not export $Name" }
    $command
}

function Get-VaultSecurityRealBaseline {
    <#
    .SYNOPSIS
        The shipped baseline as the real reader (Read-PostureBaseline of ProtectionPosture.psm1) returns it. It is read once for each test file, because the schema check of
        the reader is the slow part (and, on a machine under load, can fail once for a time-out of the pattern engine), and a copy is made by New-VaultSecurityBaseline.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    if ($null -ne $script:VaultSecurityRealBaseline) { return $script:VaultSecurityRealBaseline }
    $path = [System.IO.Path]::GetFullPath((Join-Path $script:VaultSecurityRoot '..' '..' '..' '..' 'src' 'manifests' 'catalog' 'posture-baselines' 'forge-protection-baseline.json'))
    $reader = Get-VaultSecurityRealCommand -Module ProtectionPosture -Name 'Read-PostureBaseline'
    $failure = $null
    foreach ($attempt in 1..3) {
        try { $script:VaultSecurityRealBaseline = & $reader -Path $path; return $script:VaultSecurityRealBaseline }
        catch { $failure = $_; Start-Sleep -Milliseconds 500 }
    }
    throw $failure
}

function Get-VaultSecurityMemberPath {
    <#
    .SYNOPSIS
        The paths of the members of an object that was read from JSON ('facts.softDelete.state'): the shape of a facts document without its values. Only objects are entered; a list
        (readErrors) is one member.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$Value, [string]$Prefix = '')

    if ($null -eq $Value -or $Value -isnot [pscustomobject]) { return }
    foreach ($property in $Value.PSObject.Properties) {
        $path = $(if ($Prefix.Length -eq 0) { $property.Name } else { $Prefix + '.' + $property.Name })
        $path
        Get-VaultSecurityMemberPath -Value $property.Value -Prefix $path
    }
}

function Get-VaultSecurityRegistryDifference {
    <#
    .SYNOPSIS
        The differences between the registry as data (baseline-registry.json) and the shipped baseline as the real reader
        returns it, for the checks that a module owns: the severity of each check, its variants (severityByDetail) and the settings. An empty list says that they agree.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string[]]$Check)

    $registry = Read-VaultSecurityFixture -Name 'baseline-registry.json'
    $shipped = Get-VaultSecurityRealBaseline
    foreach ($name in $Check) {
        $entry = $registry.checks.PSObject.Properties[$name]
        if ($null -eq $entry -or -not $shipped.checks.Contains($name)) { "$name is not in the registry or not in the shipped baseline"; continue }
        $real = $shipped.checks[$name]
        if ([string]$real.severity -cne [string]$entry.Value.severity) { "$name has the severity $($real.severity) in the shipped baseline and $($entry.Value.severity) in the registry" }
        $expected = @()
        $variant = $entry.Value.PSObject.Properties['severityByDetail']
        if ($null -ne $variant) { $expected = @($variant.Value.PSObject.Properties | ForEach-Object { $_.Name + '=' + $_.Value }) }
        $actual = @()
        $shippedVariant = $real.PSObject.Properties['severityByDetail']
        if ($null -ne $shippedVariant) { $actual = @($shippedVariant.Value.Keys | ForEach-Object { [string]$_ + '=' + $shippedVariant.Value[$_] }) }
        if ((@($expected | Sort-Object) -join ',') -cne (@($actual | Sort-Object) -join ',')) { "$name has the variants [$($actual -join ',')] in the shipped baseline and [$($expected -join ',')] in the registry" }
    }
    foreach ($setting in $registry.settings.PSObject.Properties) {
        if ($shipped.settings.PSObject.Properties[$setting.Name].Value -ne $setting.Value) { "the setting $($setting.Name) is $($shipped.settings.PSObject.Properties[$setting.Name].Value) in the shipped baseline and $($setting.Value) in the registry" }
    }
}

function Get-VaultSecurityAnswer {
    <#
    .SYNOPSIS
        A synthetic answer of one of the reads that a module makes besides the facts (answers.json): Group is protectedItems (the rows of the Resource Graph
        query), keyVault (the row of a key vault) or vaultProperties (the body of a vault GET), Case the name of the answer. Every call reads the file again.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][string]$Group, [Parameter(Mandatory)][string]$Case)

    $document = Read-VaultSecurityFixture -Name 'answers.json'
    $set = $document.PSObject.Properties[$Group]
    if ($null -eq $set) { throw "answers.json has no group $Group" }
    $answer = $set.Value.PSObject.Properties[$Case]
    if ($null -eq $answer) { throw "answers.json has no answer $Group/$Case" }
    , $answer.Value
}

function New-VaultSecurityRealFacts {
    <#
    .SYNOPSIS
        The REAL answer of Get-VaultFacts (VaultFacts.psm1), read over the fixtures (tests/protection-posture/fixtures/reader/vault-api) and a synthetic Backup
        vault row (row-backup-vault-synthetic.json): the Recovery Services vault rsv-main and the Backup vault bv-main, both in rg-vaults of
        the subscription 00000000-0000-0000-0000-000000000001. az is a mock in the scope of ScanEngine.Common that answers each route from this world, so the library runs
        unchanged and nothing leaves the machine. Call it from a block of a test (BeforeAll or It): it registers that mock there.

    .PARAMETER RsChange
        Dotted path under the row of the Recovery Services vault (the Resource Graph answer), new value: @{ 'properties.publicNetworkAccess' = 'Disabled' }.

    .PARAMETER BackupChange
        The same for the row of the Backup vault.

    .PARAMETER Proxy
        The answer of the Resource Guard proxy list of every vault (default: the empty list of proxies-empty.json).

    .PARAMETER DenyProxy
        The Resource Guard proxy list answers with an authorization error (the library adds the read error rbac to the vault).

    .PARAMETER NoVault
        No vault in the subscription (the library answers unavailable(no-vaults-found)).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [hashtable]$RsChange = @{},
        [hashtable]$BackupChange = @{},
        [AllowNull()][object]$Proxy = $null,
        [switch]$DenyProxy,
        [switch]$NoVault
    )

    function az { }

    $subscription = '00000000-0000-0000-0000-000000000001'
    $api = [System.IO.Path]::GetFullPath((Join-Path $script:VaultSecurityRoot '..' 'reader' 'vault-api'))
    $bind = { param([string]$Text) $Text.Replace('<guid-1>', $subscription).Replace('<name-1>', 'rg-vaults').Replace('<name-2>', 'rsv-main') }
    $rs = (ConvertFrom-Json -InputObject (& $bind ([System.IO.File]::ReadAllText((Join-Path $api 'vaults.json')))) -Depth 30).data[0]
    $backup = Read-VaultSecurityFixture -Name 'row-backup-vault-synthetic.json'
    foreach ($pair in @(@($rs, $RsChange), @($backup, $BackupChange))) {
        foreach ($path in $pair[1].Keys) { Set-VaultSecurityPathValue -Root $pair[0] -Path ([string]$path) -Value $pair[1][$path] }
    }
    $policy = @((ConvertFrom-Json -InputObject (& $bind ([System.IO.File]::ReadAllText((Join-Path $api 'policies.json')))) -Depth 30).data)
    $proxyBody = $(if ($null -ne $Proxy) { $Proxy } else { ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $api 'proxies-empty.json'))) })
    $proxyReply = @{ ExitCode = 0; Output = @(ConvertTo-Json -InputObject $proxyBody -Depth 30 -Compress) }
    if ($DenyProxy) { $proxyReply = @{ ExitCode = 1; Output = @('ERROR: Forbidden({"error":{"code":"AuthorizationFailed"}})') } }
    $world = @{
        Row           = $(if ($NoVault) { @() } else { @($rs, $backup) })
        Policy        = $policy
        Subscriptions = ConvertFrom-Json -InputObject ((& $bind ([System.IO.File]::ReadAllText((Join-Path $api 'subscriptions.json')))))
        ProxyReply    = $proxyReply
    }

    Mock az -ModuleName ScanEngine.Common -MockWith ({
            $arguments = @($args | ForEach-Object { "$_" })
            $method = ''
            $url = ''
            $bodyText = ''
            for ($index = 0; $index -lt $arguments.Count; $index++) {
                switch -CaseSensitive ($arguments[$index]) {
                    '--method' { $method = $arguments[$index + 1].ToUpperInvariant() }
                    '--url' { $url = $arguments[$index + 1] }
                    '--body' {
                        $file = $arguments[$index + 1].Substring(1)
                        if (Test-Path -LiteralPath $file -PathType Leaf) { $bodyText = [System.IO.File]::ReadAllText($file) }
                    }
                }
            }
            $query = ''
            if ($bodyText.Length -gt 0) { $query = [string](($bodyText | ConvertFrom-Json).query) }
            $global:LASTEXITCODE = 0
            if ($method -ceq 'GET' -and $url -cmatch 'backupResourceGuardProxies') {
                $global:LASTEXITCODE = $world.ProxyReply.ExitCode
                return $world.ProxyReply.Output
            }
            $body = $null
            if ($method -ceq 'POST' -and $url -cmatch 'ResourceGraph') {
                $data = @()
                if ($query -cmatch 'backuppolicies') { $data = @($world.Policy) }
                elseif ($query -cmatch '^\s*resources\b') { $data = @($world.Row) }
                $body = [ordered]@{ count = $data.Count; totalRecords = $data.Count; resultTruncated = 'false'; data = $data }
            }
            elseif ($method -ceq 'GET' -and $url -cmatch '/subscriptions\?api-version') { $body = $world.Subscriptions }
            @(ConvertTo-Json -InputObject $body -Depth 30 -Compress)
        }.GetNewClosure())

    $context = [pscustomobject]@{ RunId = ('run-' + [guid]::NewGuid().ToString('N').Substring(0, 12)); SubscriptionId = $subscription; Stage = 'protect' }
    $facts = Get-VaultSecurityRealCommand -Module VaultFacts -Name 'Get-VaultFacts'
    $answer = & $facts -Context $context -Options @{}
    Copy-VaultSecurityValue -Value $answer
}

function Set-VaultSecurityPathValue {
    <#
    .SYNOPSIS
        Sets one member of an object that was read from JSON, by a dotted path from the object ('properties.securitySettings.softDeleteSettings.state'). A member that the path
        needs and the object lacks is added.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][pscustomobject]$Root, [Parameter(Mandatory)][string]$Path, [AllowNull()][object]$Value)

    $segments = $Path.Split('.')
    $node = $Root
    for ($index = 0; $index -lt $segments.Count - 1; $index++) {
        if ($null -eq $node.PSObject.Properties[$segments[$index]]) { Add-Member -InputObject $node -NotePropertyName $segments[$index] -NotePropertyValue ([pscustomobject]@{}) }
        $node = $node.PSObject.Properties[$segments[$index]].Value
    }
    $leaf = $segments[$segments.Count - 1]
    if ($null -ne $node.PSObject.Properties[$leaf]) { $node.PSObject.Properties[$leaf].Value = $Value }
    else { Add-Member -InputObject $node -NotePropertyName $leaf -NotePropertyValue $Value }
}

function Test-VaultSecurityArtifact {
    <#
    .SYNOPSIS
        The verdict of the real artifact schema (src/scripts/dr-pipeline/schema/posture-module-artifact.schema.json) on the text of an artifact, as Test-PostureJson of
        ProtectionPosture.psm1 gives it (Test-Json -Schema), with the messages of the violations. A refusal is checked a second time, because the pattern engine of Test-Json can
        give up on a machine under load.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    if ($null -eq $script:VaultSecurityArtifactSchema) {
        $path = Join-Path $script:VaultSecurityRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'
        $script:VaultSecurityArtifactSchema = [System.IO.File]::ReadAllText([System.IO.Path]::GetFullPath($path))
    }
    $problem = $null
    $valid = $false
    foreach ($attempt in 1..2) {
        $problem = $null
        $valid = [bool](Test-Json -Json $Text -Schema $script:VaultSecurityArtifactSchema -ErrorVariable problem -ErrorAction SilentlyContinue)
        if ($valid) { break }
    }
    [pscustomobject]@{ Valid = $valid; Message = (@($problem | ForEach-Object { $_.Exception.Message }) -join ' | ') }
}

function Resolve-VaultSecurityOverride {
    <#
    .SYNOPSIS
        A test double of Resolve-PostureOverride (PIF-4) with the contract's result shape. An override whose checkId and vaultId match a finding (a
        vaultId of * matches every vault) lowers it to info and is listed in applied; the rules of validity belong to ProtectionPosture.psm1 and are not repeated here.
        An override with the reason 'reject-me' is listed in rejected and adds the finding override-invalid of severity medium.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'NowUtc', Justification = 'The double keeps the parameters of PIF-4 so that a call that passes the instant binds; it does not judge validity.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Findings,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Overrides,
        [datetime]$NowUtc
    )

    $applied = [System.Collections.Generic.List[object]]::new()
    $rejected = [System.Collections.Generic.List[object]]::new()
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($finding in $Findings) { $out.Add($finding) }
    foreach ($override in $Overrides) {
        if ([string]$override.reason -ceq 'reject-me') {
            $rejected.Add([pscustomobject]@{ checkId = [string]$override.checkId; vaultId = [string]$override.vaultId; reason = 'expired' })
            $out.Add([pscustomobject]@{ id = 'override-invalid'; severity = 'medium'; category = 'policy'; title = 'An override was rejected'; evidenceRef = 'expired' })
            continue
        }
        foreach ($finding in $out) {
            if ([string]$finding.id -ceq [string]$override.checkId -and ([string]$override.vaultId -ceq '*' -or [string]$override.vaultId -ceq [string]$finding.resourceRef)) {
                $finding.severity = 'info'
                if (-not $applied.Contains($override)) { $applied.Add($override) }
            }
        }
    }
    [pscustomobject]@{ findings = $out.ToArray(); applied = $applied.ToArray(); rejected = $rejected.ToArray() }
}

function New-VaultSecurityContext {
    <#
    .SYNOPSIS
        A stage context for the stage protect, built by New-StageContext (the one constructor), with a twin network id that lies in the twin group, so that
        no read of Azure is made.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [AllowNull()][pscustomobject]$Manifest = $null,
        [AllowNull()][Nullable[datetime]]$DeadlineUtc = $null
    )

    $subscription = '00000000-0000-0000-0000-000000000000'
    $arguments = @{
        Stage          = 'protect'
        RunId          = 'vault-security-001'
        SubscriptionId = $subscription
        Region         = 'westus'
        SourceCellRg   = 'rg-source'
        TwinRg         = 'rg-twin'
        CellType       = 'validation-twin'
        ArtifactsDir   = $ArtifactsDir
        Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "/subscriptions/$subscription/resourceGroups/rg-twin/providers/Microsoft.Network/virtualNetworks/vnet-fixture" } } }
        DeadlineUtc    = $(if ($null -ne $DeadlineUtc) { $DeadlineUtc } else { [datetime]::UtcNow.AddMinutes(5) })
    }
    if ($null -ne $Manifest) { $arguments['Manifest'] = $Manifest }
    New-StageContext @arguments
}

function New-VaultSecurityManifest {
    <#
    .SYNOPSIS
        A manifest with spec.source.backupProvider (and, when given, the deprecated spec.source.backupPartner).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][string]$Provider = $null, [AllowNull()][string]$Partner = $null)

    $source = [ordered]@{ production = 'rg-source' }
    if ($null -ne $Provider) { $source['backupProvider'] = $Provider }
    if ($null -ne $Partner) { $source['backupPartner'] = $Partner }
    [pscustomobject]@{ spec = [pscustomobject]@{ source = [pscustomobject]$source } }
}

function New-VaultSecurityRestFailure {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Exception])]
    param([int]$StatusCode = 403)

    [ScanAzRestFailed]::new(1, $StatusCode, 'AuthorizationFailed', [string[]]@(), ('az rest GET failed: exit code 1, status {0}, service code AuthorizationFailed.' -f $StatusCode))
}

function New-VaultSecurityDeadlineFailure {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Exception])]
    param()

    [ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.')
}

function New-VaultSecurityFailure {
    <#
    .SYNOPSIS
        The exception of a kind of failure of a read: denied (403), unauthorized (401), server-error (500), deadline (the typed deadline error) or plain (any other).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Exception])]
    param([Parameter(Mandatory)][ValidateSet('denied', 'unauthorized', 'server-error', 'deadline', 'plain')][string]$Kind)

    switch ($Kind) {
        'denied' { New-VaultSecurityRestFailure -StatusCode 403 }
        'unauthorized' { New-VaultSecurityRestFailure -StatusCode 401 }
        'server-error' { New-VaultSecurityRestFailure -StatusCode 500 }
        'deadline' { New-VaultSecurityDeadlineFailure }
        default { [System.InvalidOperationException]::new('the read failed') }
    }
}

function Invoke-VaultSecurityRest {
    <#
    .SYNOPSIS
        The double of Invoke-ScanAzRest: records the call in $VaultTest.AzureCall and answers from $VaultTest.RestRoute, a list of @{ Prefix; Answer } entries
        in order (the first prefix that the uri starts with wins). An Answer that is an exception is thrown. A call that no route names throws, so that a
        module can never make a read that a test did not plan.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][string]$Uri, [string]$Method = 'GET')

    $VaultTest.AzureCall.Add([pscustomobject]@{ Kind = 'rest'; Method = $Method; Uri = $Uri; Query = '' })
    foreach ($route in $VaultTest.RestRoute) {
        if ($Uri.StartsWith([string]$route.Prefix, [System.StringComparison]::Ordinal)) {
            if ($route.Answer -is [System.Exception]) { throw $route.Answer }
            return $route.Answer
        }
    }
    throw "an unplanned REST call: $Uri"
}

function Invoke-VaultSecurityGraph {
    <#
    .SYNOPSIS
        The double of Invoke-ScanAzGraph: records the call in $VaultTest.AzureCall and answers from $VaultTest.GraphRoute, a list of @{ Contains; Rows } entries in
        order (the first entry whose text the query contains wins; Rows may be an exception, which is thrown; Truncated: $true marks the answer as truncated; an entry
        with an Answer member returns that object as it is, so that a case can plant an answer whose Truncated is no boolean or is missing).
        A query that no entry names throws.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Query, [string]$SubscriptionId = '')

    $VaultTest.AzureCall.Add([pscustomobject]@{ Kind = 'graph'; Method = 'POST'; Uri = $SubscriptionId; Query = $Query })
    foreach ($route in $VaultTest.GraphRoute) {
        if ($Query.IndexOf([string]$route.Contains, [System.StringComparison]::Ordinal) -ge 0) {
            if ($route.ContainsKey('Answer')) { return $route.Answer }
            if ($route.Rows -is [System.Exception]) { throw $route.Rows }
            return [pscustomobject]@{ Rows = [object[]]@($route.Rows); Truncated = [bool]$route.Truncated }
        }
    }
    throw "an unplanned Resource Graph query: $Query"
}

function New-VaultSecurityTestState {
    <#
    .SYNOPSIS
        The state of one test file, a hashtable that the file keeps in $script:VaultTest (BeforeAll) and empties before each test with Reset-VaultSecurityTestState.

    .DESCRIPTION
        The doubles of Register-VaultSecurityMock run while the module script is running, and there $script: is the scope of that script file and not the one of the
        test: a double that read $script:Answer would find nothing and throw. They read the state by its plain name, $VaultTest, which the scopes of the whole call
        chain see. Members: FactsAnswer (the answer of Get-VaultFacts, or the exception that it throws), BaselineAnswer, BaselineError and OverrideError (an exception
        that the double throws), RestRoute and GraphRoute (the tables of the two Azure doors) and the lists of the calls that were made: AzureCall, FactsCall,
        FindingCall and OverrideCall; RealOverride (true: Resolve-PostureOverride is the real function and not the double of the kit).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $state = @{}
    Reset-VaultSecurityTestState -State $state
    $state
}

function Reset-VaultSecurityTestState {
    <#
    .SYNOPSIS
        Empties the state of a test file before each test. -Setting changes the settings of the baseline that the state starts with (the baseline of the kit is the
        shipped one, whose settings say that a platform-managed key is fine: a test of the key-choice check asks for a customer key here).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$State, [hashtable]$Setting = @{})

    $State['AzureCall'] = [System.Collections.Generic.List[object]]::new()
    $State['FactsCall'] = [System.Collections.Generic.List[object]]::new()
    $State['FindingCall'] = [System.Collections.Generic.List[object]]::new()
    $State['OverrideCall'] = [System.Collections.Generic.List[object]]::new()
    $State['RestRoute'] = @()
    $State['GraphRoute'] = @()
    $State['FactsAnswer'] = New-VaultSecurityFacts
    $State['BaselineAnswer'] = New-VaultSecurityBaseline -Setting $Setting
    $State['BaselineError'] = $null
    $State['OverrideError'] = $null
    $State['RealOverride'] = $false
}

function Register-VaultSecurityMock {
    <#
    .SYNOPSIS
        The six doubles that every vault security test file needs, in the block that calls it (its BeforeAll, after the import of the real libraries): Get-VaultFacts,
        Read-PostureBaseline, New-PostureFinding, Resolve-PostureOverride, Invoke-ScanAzRest and Invoke-ScanAzGraph.

    .DESCRIPTION
        None has a parameter filter (Pester 6 asks for a throwing default beside a filtered double). Each answers from $VaultTest and records its call there. New-PostureFinding
        is no double of the function: it records the call and forwards it to the REAL function of ProtectionPosture.psm1, so that the severity, the variant, the cap of a preview
        region, the title and the members of a finding are the library's. Resolve-PostureOverride is the double of the kit unless $VaultTest.RealOverride is true. The two Azure
        doors throw for a call that the test did not plan a route for, so a module cannot make a call that no test knows about.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param()

    Mock Get-VaultFacts {
        $VaultTest.FactsCall.Add([pscustomobject]@{ Option = $Options })
        if ($VaultTest.FactsAnswer -is [System.Exception]) { throw $VaultTest.FactsAnswer }
        $VaultTest.FactsAnswer
    }
    Mock Read-PostureBaseline {
        if ($null -ne $VaultTest.BaselineError) { throw $VaultTest.BaselineError }
        $VaultTest.BaselineAnswer
    }
    Mock New-PostureFinding {
        $VaultTest.FindingCall.Add([pscustomobject]@{ Check = $Check; Preview = [bool]$Preview; Detail = $Detail })
        & (Get-VaultSecurityRealCommand -Module ProtectionPosture -Name 'New-PostureFinding') @PesterBoundParameters
    }
    Mock Resolve-PostureOverride {
        $VaultTest.OverrideCall.Add([pscustomobject]@{ Findings = @($Findings); Overrides = @($Overrides) })
        if ($null -ne $VaultTest.OverrideError) { throw $VaultTest.OverrideError }
        if ($VaultTest.RealOverride) { return (& (Get-VaultSecurityRealCommand -Module ProtectionPosture -Name 'Resolve-PostureOverride') @PesterBoundParameters) }
        Resolve-VaultSecurityOverride -Findings $Findings -Overrides $Overrides
    }
    Mock Invoke-ScanAzRest { Invoke-VaultSecurityRest -Uri $Uri -Method $(if ($PSBoundParameters.ContainsKey('Method')) { $Method } else { 'GET' }) }
    Mock Invoke-ScanAzGraph { Invoke-VaultSecurityGraph -Query $Query -SubscriptionId $SubscriptionId }
}

function Invoke-VaultModuleRun {
    <#
    .SYNOPSIS
        Runs a module script as the orchestrator does (-Context and -Options) and returns what the tests judge: the number of objects that it wrote to the
        pipeline, the first of them (the result), the warnings, the artifact that it wrote (parsed) and every file under the artifacts folder. It throws when
        a finding of the run was built with a detail of more than 80 characters (the real New-PostureFinding cuts such a detail in the middle of a word).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Option = @{},
        [switch]$PassWhatIf
    )

    $warning = $null
    $output = if ($PassWhatIf) { @(& $Path -Context $Context -Options $Option -WhatIf -WarningVariable warning 3>$null) } else { @(& $Path -Context $Context -Options $Option -WarningVariable warning 3>$null) }
    $id = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    $file = Join-Path $Context.ArtifactsDir 'posture' "$id.json"
    $artifact = $null
    $artifactText = ''
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        $artifactText = [System.IO.File]::ReadAllText($file)
        $artifact = ConvertFrom-Json -InputObject $artifactText -Depth 30
    }
    $written = @()
    if (Test-Path -LiteralPath $Context.ArtifactsDir -PathType Container) {
        $written = @(Get-ChildItem -LiteralPath $Context.ArtifactsDir -Recurse -File | ForEach-Object { [System.IO.Path]::GetRelativePath($Context.ArtifactsDir, $_.FullName).Replace('\', '/') })
    }
    # The findings are built by the REAL New-PostureFinding, which cuts a detail of more than 80 characters in the middle of a word: no run of any test may pass one.
    $tooLong = @($VaultTest.FindingCall | Where-Object { $_.Detail -is [string] -and $_.Detail.Length -gt 80 })
    if ($tooLong.Count -gt 0) { throw ('{0} was given a detail of {1} characters, and New-PostureFinding cuts one of more than 80 in the middle of a word: {2}' -f $tooLong[0].Check, $tooLong[0].Detail.Length, $tooLong[0].Detail) }
    [pscustomobject]@{ Count = $output.Count; Result = $(if ($output.Count -ge 1) { $output[0] } else { $null }); Warning = @($warning); Artifact = $artifact; ArtifactText = $artifactText; File = $written }
}

function Invoke-VaultSecurityCase {
    <#
    .SYNOPSIS
        One run of a module script for a case: the answer of Get-VaultFacts (a facts document, or an exception that it throws), the options and the manifest, with a
        fresh artifacts folder under -Root. The state of the test file ($VaultTest) holds the other answers (the baseline, the routes of the Azure doors).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Root,
        [AllowNull()][object]$Facts = $null,
        [hashtable]$Option = @{},
        [AllowNull()][pscustomobject]$Manifest = $null,
        [switch]$PassWhatIf
    )

    $VaultTest.FactsAnswer = $(if ($null -ne $Facts) { $Facts } else { New-VaultSecurityFacts })
    $context = New-VaultSecurityContext -ArtifactsDir (Join-Path $Root ([guid]::NewGuid().ToString('N'))) -Manifest $Manifest
    Invoke-VaultModuleRun -Path $Path -Context $context -Option $Option -PassWhatIf:$PassWhatIf
}

function Get-VaultSecurityFinding {
    <#
    .SYNOPSIS
        The findings of the result of a run, all of them or those of one check id (an exact, case-sensitive match), always as a list.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Run, [string]$Check = '')

    , @($Run.Result.findings | Where-Object { $Check.Length -eq 0 -or $_.id -ceq $Check })
}

function Invoke-VaultModulePreflight {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Option = @{})

    , @(& $Path -Context $Context -Options $Option -Preflight)
}

function Invoke-VaultModuleInChild {
    <#
    .SYNOPSIS
        Proves that a module imports the real posture libraries when no posture function is defined. It copies the script and the real common libraries into a
        tree under -Work, plants two posture libraries of its own next to them (Get-VaultFacts answers unavailable with the reason no-vaults-found, a word of the facts that the module
        keeps and that the real library cannot give in this tree: its context holds no subscription) and runs the script in a fresh pwsh: the result can only say no-vaults-found when
        the script imported both planted libraries.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$Script,
        [Parameter(Mandatory)][string]$Work
    )

    $tree = Join-Path $Work ('tree-' + [guid]::NewGuid().ToString('N'))
    $lib = Join-Path $tree 'src' 'scripts' 'dr-pipeline' 'lib'
    $protect = Join-Path $tree 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect'
    $registry = Join-Path $tree 'src' 'manifests' 'catalog' 'stage-modules'
    $schema = Join-Path $tree 'src' 'scripts' 'dr-pipeline' 'schema'
    foreach ($folder in @($lib, $protect, $registry, $schema)) { [void][System.IO.Directory]::CreateDirectory($folder) }
    $realLib = Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    foreach ($name in 'ScanJson', 'ScanEngine.Common', 'ScanQuery', 'StageModule.Common') { Copy-Item -LiteralPath (Join-Path $realLib "$name.psm1") -Destination $lib }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'stage-module-result.schema.json') -Destination $schema
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json') -Destination $registry
    Copy-Item -LiteralPath $Script -Destination $protect
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText((Join-Path $lib 'VaultFacts.psm1'), @'
function Get-VaultFacts {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{})
    [pscustomobject]@{ vaults = @(); coverage = [pscustomobject]@{ state = 'unavailable'; reason = 'no-vaults-found' } }
}
Export-ModuleMember -Function Get-VaultFacts
'@, $utf8)
    [System.IO.File]::WriteAllText((Join-Path $lib 'ProtectionPosture.psm1'), @'
function Read-PostureBaseline {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    [pscustomobject]@{ id = 'planted'; version = '0.0.1'; checks = @{} }
}
function New-PostureFinding {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Check, [Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][pscustomobject]$Baseline, [switch]$Preview, [string]$Detail)
    [pscustomobject]@{ id = $Check; severity = 'info'; category = 'posture'; title = 'planted' }
}
function Resolve-PostureOverride {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Findings, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Overrides, [datetime]$NowUtc)
    [pscustomobject]@{ findings = $Findings; applied = @(); rejected = @() }
}
Export-ModuleMember -Function Read-PostureBaseline, New-PostureFinding, Resolve-PostureOverride
'@, $utf8)
    $artifacts = Join-Path $tree 'artifacts'
    $command = @(
        '$ErrorActionPreference = ''Stop'''
        '$context = [pscustomobject]@{ Stage = ''protect''; ArtifactsDir = ''' + $artifacts.Replace('''', '''''') + ''' }'
        '$names = @(''Get-VaultFacts'', ''Read-PostureBaseline'', ''New-PostureFinding'', ''Resolve-PostureOverride'' | Where-Object { $null -ne (Get-Command -Name $_ -CommandType Function -ErrorAction SilentlyContinue) })'
        '$result = @(& ''' + (Join-Path $protect (Split-Path -Leaf $Script)).Replace('''', '''''') + ''' -Context $context -Options @{})'
        '''JSON:'' + (ConvertTo-Json -InputObject ([ordered]@{ defined = $names.Count; count = $result.Count; state = $result[0].coverage.state; reason = $result[0].coverage.reason; id = $result[0].module.id }) -Compress)'
    ) -join "`n"
    $output = @(& pwsh -NoProfile -NonInteractive -Command $command 2>&1 | ForEach-Object { "$_" })
    $line = @($output | Where-Object { $_.StartsWith('JSON:', [System.StringComparison]::Ordinal) } | Select-Object -Last 1)
    if ($line.Count -eq 0) { return [pscustomobject]@{ Ok = $false; Output = ($output -join "`n"); defined = -1; count = 0; state = ''; reason = ''; id = '' } }
    $answer = ConvertFrom-Json -InputObject $line[0].Substring(5)
    [pscustomobject]@{ Ok = $true; Output = ''; defined = $answer.defined; count = $answer.count; state = $answer.state; reason = $answer.reason; id = $answer.id }
}

function Remove-VaultSecurityOwnModule {
    <#
    .SYNOPSIS
        Removes the repository modules that a test file loaded and no module that was loaded before it (-Before: their names). A module that an earlier file loaded
        stays: it is read-only while the others go, because Remove-Module also removes the modules that the removed one imported.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string[]]$Before)

    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $added = @($loaded | Where-Object { $_.Name -notin $Before } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loaded | Where-Object { $_.Name -in $Before -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($added.Count -gt 0) { Remove-Module -Name $added -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}
