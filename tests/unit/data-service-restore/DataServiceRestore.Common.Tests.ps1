#Requires -Version 7.4
#Requires -Modules Pester

# The tests of src/scripts/dr-pipeline/lib/DataServiceRestore.Common.psm1, the module that the six providers and the seven
# cleanup handlers share. They specify it, and an expected value is never changed to make the module pass. This file holds the common functions and the two thin wrappers over the tag proof and the delete of the stage-module framework;
# DataServiceRestore.Network.Tests.ps1 holds the three network functions (the private access, the flexible-server network, the privacy check).
#
# The design that these tests pin:
#   - a check is { id, state, reason } with state pass, unavailable or whatif (the shape of Test-RestorePreflight); a function that can answer
#     unavailable(<reason>) returns such an object with the id of the reason (retention, customer-config, target-vnet, private-dns) and adds its result members
#     to a pass. A reason that a person reads is a sentence; a reason that the executor reads (a provenance verdict) is a token.
#   - the typed errors are ErrorRecords whose FullyQualifiedErrorId is the name: DataRestoreUnknownService, DataRestoreKindUnsupported,
#     DataRestoreWriteRefused (its exception has a Reason token) and DataRestoreNotProven.
#   - Get-DataRestoreApiVersion knows eight services: the six provider ids, private-access (Microsoft.Network virtual networks, private endpoints and zone
#     groups) and private-dns (zones and links); the values come from the recorded manifest of the live reads (not part of this repository).
#   - the stage-module framework's Test-RunTagProvenance compares the tag drillId with Context.RunId (not with the createdByRunId of the ref: the executor checks that before it
#     calls a handler) and returns { exists, proven, reason }; it throws only the errors of the Azure wrapper. The wrapper of this group maps every throw
#     to { exists: true, proven: false, reason: proof-unavailable }.
#
# Every Azure call goes through the strict fake of az (New-DataRestoreMock) in the scope of ScanEngine.Common: the real Invoke-ScanAzRest, the
# real Invoke-ScanAzGraph, the real Test-RunTagProvenance and the real Add-RestoreCleanupRef run; Invoke-CleanupDelete and Test-RunTagProvenance are
# mocked only where a test needs to see or to force their answer (each Mock without a parameter filter is the default that throws). Nothing reaches Azure.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:Lib 'DataServiceRestore.Common.psm1'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ScanQuery', 'StageOrchestrator', 'RestoreProvider', 'ForgeRunTag') { Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop }
    # The module does not exist yet: this import is the first red.
    Import-Module $script:ModulePath -ErrorAction Stop
    $script:Tokens = $null
    $script:Errors = $null
    $script:ModuleAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$script:Tokens, [ref]$script:Errors)
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)

    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Run = 'dr-20261107-0a1b2c3d'
    $script:TwinRg = "rg-forge-vtwin-$script:Run"
    $script:Api = '2023-08-01'
    $script:Sentinel = 'sentinel-body-4f9c1e'

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Get-FunctionAst {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Name', Justification = 'Used inside a script block that the analyzer does not follow.')]
        param([Parameter(Mandatory)][string]$Name)
        @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and [string]::Equals($node.Name, $Name, [System.StringComparison]::Ordinal) }, $true))[0]
    }

    function New-Ref {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Id, [string]$RunId = $script:Run)
        [pscustomobject]@{ kind = $Kind; resourceId = $Id; createdByRunId = $RunId }
    }

    function New-Context {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test helper that builds in-memory data.')]
        param([hashtable]$Option = @{}, [string]$Subscription = $script:Sub, [string]$ProductionGroup = 'rg-prod-app')
        New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -Option $Option -SubscriptionId $Subscription -ProductionGroup $ProductionGroup
    }

    # Everything a call writes to any stream, as text, so that a test can look for what must never be there.
    function Get-AllStreamText {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Script', Justification = 'Used inside a script block that the analyzer does not follow.')]
        param([Parameter(Mandatory)][scriptblock]$Script)
        $records = & {
            $VerbosePreference = 'Continue'
            $DebugPreference = 'Continue'
            $InformationPreference = 'Continue'
            $WarningPreference = 'Continue'
            try { [void](& $Script) } catch { [void]$_ }
        } 4>&1 5>&1 3>&1 6>&1 2>&1
        (@($records | ForEach-Object { [string]$_ }) -join "`n")
    }
}

AfterAll {
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'the surface of the module' {

    It 'exports exactly the twelve functions' {
        $exported = @((Get-Module -Name DataServiceRestore.Common).ExportedFunctions.Keys | Sort-Object)
        $expected = @('Assert-DataRestoreWriteTarget', 'Get-DataRestoreApiVersion', 'Invoke-DataRestoreArmDelete', 'New-DataRestoreFlexibleNetwork', 'New-DataRestoreName', 'New-DataRestorePrivateAccess', 'Resolve-DataRestoreSource', 'Resolve-RestoreAdminPrincipal', 'Test-DataRestoreRunProvenance', 'Test-DataRestoreWindow', 'Test-RestoredResourcePrivate', 'Wait-DataRestoreResource')
        ($exported -join ',') | Should -BeExactly ($expected -join ',')
        @((Get-Module -Name DataServiceRestore.Common).ExportedVariables.Keys).Count | Should -Be 0
        @((Get-Module -Name DataServiceRestore.Common).ExportedCmdlets.Keys).Count | Should -Be 0
    }

    It 'gives <Name> its parameters: the mandatory ones by name, and no other but <Optional>' -ForEach @(
        @{ Name = 'Get-DataRestoreApiVersion'; Mandatory = @('Service'); Optional = @() }
        @{ Name = 'Resolve-DataRestoreSource'; Mandatory = @('Context', 'Options', 'ResourceType'); Optional = @() }
        @{ Name = 'Test-DataRestoreWindow'; Mandatory = @('RequestedAt', 'EarliestAt', 'LatestAt', 'Window'); Optional = @() }
        @{ Name = 'New-DataRestoreName'; Mandatory = @('Kind', 'RunId'); Optional = @() }
        @{ Name = 'Resolve-RestoreAdminPrincipal'; Mandatory = @('Options'); Optional = @('Context') }
        @{ Name = 'Wait-DataRestoreResource'; Mandatory = @('ResourceId', 'ApiVersion', 'ReadyWhen', 'DeadlineUtc'); Optional = @('PollSeconds') }
        @{ Name = 'New-DataRestorePrivateAccess'; Mandatory = @('Context', 'TargetResourceId', 'Kind'); Optional = @('GroupId', 'WhatIf', 'Confirm') }
        @{ Name = 'New-DataRestoreFlexibleNetwork'; Mandatory = @('Context', 'Kind'); Optional = @('Options', 'WhatIf', 'Confirm') }
        @{ Name = 'Test-RestoredResourcePrivate'; Mandatory = @('Resource', 'Kind', 'Context'); Optional = @() }
        @{ Name = 'Assert-DataRestoreWriteTarget'; Mandatory = @('Context', 'ResourceId'); Optional = @() }
        @{ Name = 'Test-DataRestoreRunProvenance'; Mandatory = @('Ref', 'Context'); Optional = @() }
        @{ Name = 'Invoke-DataRestoreArmDelete'; Mandatory = @('Ref', 'ApiVersion', 'Context'); Optional = @('WhatIf', 'Confirm') }
    ) {
        $command = Get-Command -Module DataServiceRestore.Common -Name $Name
        $common = @('Verbose', 'Debug', 'ErrorAction', 'WarningAction', 'InformationAction', 'ProgressAction', 'ErrorVariable', 'WarningVariable', 'InformationVariable', 'OutVariable', 'OutBuffer', 'PipelineVariable')
        $declared = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common })
        $mandatory = @($command.Parameters.Values | Where-Object { $_.Name -cnotin $common } | Where-Object { @($_.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0 } | ForEach-Object { $_.Name })
        (($mandatory | Sort-Object) -join ',') | Should -BeExactly (($Mandatory | Sort-Object) -join ',')
        $extra = @($declared | Where-Object { $_ -cnotin $Mandatory -and $_ -cnotin $Optional })
        $extra | Should -Be @()
        foreach ($required in $Mandatory) { $declared | Should -Contain $required }
    }

    It 'gives the state-changing functions ShouldProcess, and the delete wrapper the impact High' {
        foreach ($name in @('New-DataRestorePrivateAccess', 'New-DataRestoreFlexibleNetwork', 'Invoke-DataRestoreArmDelete')) {
            (Get-Command -Module DataServiceRestore.Common -Name $name).Parameters.ContainsKey('WhatIf') | Should -BeTrue -Because "$name changes things"
        }
        $attribute = (Get-FunctionAst -Name 'Invoke-DataRestoreArmDelete').Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' }
        $text = $attribute.Extent.Text
        $text | Should -Match 'SupportsShouldProcess'
        $text | Should -Match "ConfirmImpact\s*=\s*'High'"
    }

    It 'gives no function a parameter that is named like a secret' {
        foreach ($command in @(Get-Command -Module DataServiceRestore.Common)) {
            foreach ($parameter in $command.Parameters.Keys) { (Test-DataRestoreSecretName -Name $parameter) | Should -BeFalse -Because "$($command.Name) has a parameter $parameter" }
        }
    }
}

Describe 'Get-DataRestoreApiVersion' {

    It 'returns the api-version of <Service>, written yyyy-mm-dd or yyyy-mm-dd-preview, the same on every call' -ForEach @(
        @{ Service = 'azure-sql-restore' }, @{ Service = 'sql-vm-restore' }, @{ Service = 'postgres-flex-restore' }, @{ Service = 'mysql-flex-restore' }
        @{ Service = 'cosmos-restore' }, @{ Service = 'aks-backup-restore' }, @{ Service = 'private-access' }, @{ Service = 'private-dns' }
    ) {
        $version = Get-DataRestoreApiVersion -Service $Service
        $version | Should -BeOfType [string]
        $version | Should -MatchExactly '^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$'
        (Get-DataRestoreApiVersion -Service $Service) | Should -BeExactly $version
    }

    It 'raises the typed DataRestoreUnknownService for <Why>' -ForEach @(
        @{ Why = 'a service that does not exist'; Value = 'redis-restore' }
        @{ Why = 'a provider id in another letter case'; Value = 'Azure-Sql-Restore' }
        @{ Why = 'an id with a zero-width space'; Value = ('azure-sql-restore' + [char]0x200B) }
        @{ Why = 'an id with a soft hyphen inside it'; Value = ('azure-' + [char]0x00AD + 'sql-restore') }
        @{ Why = 'an id with a trailing line feed'; Value = "azure-sql-restore`n" }
        @{ Why = 'an empty text'; Value = '' }
        @{ Why = 'a space'; Value = ' ' }
        @{ Why = 'a wildcard'; Value = '*' }
    ) {
        $failure = Get-Failure { Get-DataRestoreApiVersion -Service $Value }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreUnknownService'
    }

    It 'names no value of the caller in the message of the typed error' {
        $failure = Get-Failure { Get-DataRestoreApiVersion -Service 'secret-service-name-9' }
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreUnknownService'
        $failure.Exception.Message | Should -Not -Match 'secret-service-name-9'
    }

    It 'takes every value from the recorded manifest of the live reads: the api-version of a provider is the apiVersion of its entry, and the private-access ones sit in privateAccess' {
        $manifestPath = Join-Path $script:RepoRoot 'tests' 'data-service-restore' 'fixtures' 'api' 'outcome.json'
        if (Skip-WhenNoRecording -Path $manifestPath) { return }
        $manifest = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($manifestPath)) -AsHashtable
        foreach ($provider in @('azure-sql-restore', 'sql-vm-restore', 'postgres-flex-restore', 'mysql-flex-restore', 'cosmos-restore', 'aks-backup-restore')) {
            (Get-DataRestoreApiVersion -Service $provider) | Should -BeExactly ([string]$manifest['providers'][$provider]['apiVersion'])
        }
        (Get-DataRestoreApiVersion -Service 'private-access') | Should -BeExactly ([string]$manifest['privateAccess']['apiVersions']['privateAccess'])
        (Get-DataRestoreApiVersion -Service 'private-dns') | Should -BeExactly ([string]$manifest['privateAccess']['apiVersions']['privateDns'])
    }
}

Describe 'Test-DataRestoreWindow' {

    BeforeAll {
        $script:Early = [datetime]::new(2026, 10, 13, 8, 0, 0, [System.DateTimeKind]::Utc)
        $script:Late = [datetime]::new(2026, 11, 7, 8, 0, 0, [System.DateTimeKind]::Utc)
        $script:Seven = [timespan]::FromDays(7)
    }

    It 'passes a time inside the window, at both ends of it too, as a check of the id retention' -ForEach @(
        @{ Name = 'in the middle'; At = [datetime]::new(2026, 10, 20, 0, 0, 0, [System.DateTimeKind]::Utc) }
        @{ Name = 'at the earliest point'; At = [datetime]::new(2026, 10, 13, 8, 0, 0, [System.DateTimeKind]::Utc) }
        @{ Name = 'at the latest point'; At = [datetime]::new(2026, 11, 7, 8, 0, 0, [System.DateTimeKind]::Utc) }
    ) {
        $check = Test-DataRestoreWindow -RequestedAt $At -EarliestAt $script:Early -LatestAt $script:Late -Window $script:Seven
        $check.id | Should -BeExactly 'retention'
        $check.state | Should -BeExactly 'pass'
        $check.reason | Should -BeNullOrEmpty
    }

    It 'is unavailable one second before the earliest point and names the window in its sentence' {
        $at = [datetime]::new(2026, 9, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        $check = Test-DataRestoreWindow -RequestedAt $at -EarliestAt $script:Early -LatestAt $script:Late -Window $script:Seven
        $check.id | Should -BeExactly 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'requested 2026-09-01T00:00:00Z is before the earliest restore point 2026-10-13T08:00:00Z (window 7 days)'
        (Test-DataRestoreWindow -RequestedAt $script:Early.AddSeconds(-1) -EarliestAt $script:Early -LatestAt $script:Late -Window $script:Seven).state | Should -BeExactly 'unavailable'
    }

    It 'is unavailable one second after the latest point and says so' {
        $check = Test-DataRestoreWindow -RequestedAt $script:Late.AddSeconds(1) -EarliestAt $script:Early -LatestAt $script:Late -Window ([timespan]::FromDays(35))
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'requested 2026-11-07T08:00:01Z is after the latest restore point 2026-11-07T08:00:00Z (window 35 days)'
    }

    It 'is unavailable for an empty window: <Name>' -ForEach @(
        @{ Name = 'the earliest point after the latest'; Early = [datetime]::new(2026, 11, 8, 0, 0, 0, [System.DateTimeKind]::Utc); Late = [datetime]::new(2026, 11, 1, 0, 0, 0, [System.DateTimeKind]::Utc); Span = [timespan]::FromDays(7) }
        @{ Name = 'a window of no days'; Early = [datetime]::new(2026, 10, 1, 0, 0, 0, [System.DateTimeKind]::Utc); Late = [datetime]::new(2026, 11, 1, 0, 0, 0, [System.DateTimeKind]::Utc); Span = [timespan]::Zero }
        @{ Name = 'a negative window'; Early = [datetime]::new(2026, 10, 1, 0, 0, 0, [System.DateTimeKind]::Utc); Late = [datetime]::new(2026, 11, 1, 0, 0, 0, [System.DateTimeKind]::Utc); Span = [timespan]::FromDays(-7) }
    ) {
        $check = Test-DataRestoreWindow -RequestedAt ([datetime]::new(2026, 10, 15, 0, 0, 0, [System.DateTimeKind]::Utc)) -EarliestAt $Early -LatestAt $Late -Window $Span
        $check.id | Should -BeExactly 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'window'
    }

    It 'is unavailable for a window that has no earliest or no latest point' {
        $at = [datetime]::new(2026, 10, 15, 0, 0, 0, [System.DateTimeKind]::Utc)
        (Test-DataRestoreWindow -RequestedAt $at -EarliestAt $null -LatestAt $script:Late -Window $script:Seven).state | Should -BeExactly 'unavailable'
        (Test-DataRestoreWindow -RequestedAt $at -EarliestAt $script:Early -LatestAt $null -Window $script:Seven).state | Should -BeExactly 'unavailable'
    }

    It 'compares instants: a local time is converted, and the sentence writes UTC' {
        $local = [datetime]::new(2026, 10, 20, 0, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime()
        $local.Kind | Should -Be ([System.DateTimeKind]::Local)
        (Test-DataRestoreWindow -RequestedAt $local -EarliestAt $script:Early -LatestAt $script:Late -Window $script:Seven).state | Should -BeExactly 'pass'
        $before = [datetime]::new(2026, 10, 12, 20, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime()
        $check = Test-DataRestoreWindow -RequestedAt $before -EarliestAt $script:Early -LatestAt $script:Late -Window $script:Seven
        $check.reason | Should -MatchExactly '^requested 2026-10-12T20:00:00Z is before'
    }

    It 'refuses a time of unspecified kind, which could be read hours off, for each of the three instants' {
        $unspecified = [datetime]::new(2026, 10, 20, 0, 0, 0, [System.DateTimeKind]::Unspecified)
        { Test-DataRestoreWindow -RequestedAt $unspecified -EarliestAt $script:Early -LatestAt $script:Late -Window $script:Seven } | Should -Throw
        { Test-DataRestoreWindow -RequestedAt $script:Early -EarliestAt $unspecified -LatestAt $script:Late -Window $script:Seven } | Should -Throw
        { Test-DataRestoreWindow -RequestedAt $script:Early -EarliestAt $script:Early -LatestAt $unspecified -Window $script:Seven } | Should -Throw
    }

    It 'writes the same sentence under a culture that formats dates differently' {
        $previous = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [cultureinfo]::GetCultureInfo('ar-SA')
            $check = Test-DataRestoreWindow -RequestedAt ([datetime]::new(2026, 9, 1, 0, 0, 0, [System.DateTimeKind]::Utc)) -EarliestAt $script:Early -LatestAt $script:Late -Window $script:Seven
            $check.reason | Should -BeExactly 'requested 2026-09-01T00:00:00Z is before the earliest restore point 2026-10-13T08:00:00Z (window 7 days)'
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $previous }
    }
}

Describe 'New-DataRestoreName' {

    It 'gives <Kind> the prefix <Prefix>, a hash of 10 lower-case hex digits and a name inside <Limit> characters' -ForEach @(
        @{ Kind = 'sql-server'; Prefix = 'sql-'; Limit = 63 }
        @{ Kind = 'sql-database'; Prefix = 'sqldb-'; Limit = 128 }
        @{ Kind = 'postgres-server'; Prefix = 'psql-'; Limit = 63 }
        @{ Kind = 'mysql-server'; Prefix = 'mysql-'; Limit = 63 }
        @{ Kind = 'cosmos-account'; Prefix = 'cosmos-'; Limit = 44 }
        @{ Kind = 'aks-cluster'; Prefix = 'aks-'; Limit = 63 }
        @{ Kind = 'aks-staging-storage'; Prefix = 'stg'; Limit = 24 }
        @{ Kind = 'aks-extension-storage'; Prefix = 'ste'; Limit = 24 }
        @{ Kind = 'private-endpoint'; Prefix = 'pep-'; Limit = 80 }
    ) {
        $name = New-DataRestoreName -Kind $Kind -RunId $script:Run
        $name | Should -MatchExactly ('^' + [regex]::Escape($Prefix) + '[0-9a-f]{10}$')
        $name.Length | Should -BeLessOrEqual $Limit
        $name | Should -BeExactly $name.ToLowerInvariant()
    }

    It 'keeps the name of a storage account to lower-case letters and digits, 3 to 24 characters, because the service allows no dash' {
        foreach ($kind in @('aks-staging-storage', 'aks-extension-storage')) {
            (New-DataRestoreName -Kind $kind -RunId $script:Run) | Should -MatchExactly '^[a-z0-9]{3,24}$'
        }
    }

    It 'is deterministic: the same kind and run id give the same name on every call, so a provider knows the resource id before it creates the resource' {
        $first = New-DataRestoreName -Kind 'sql-server' -RunId $script:Run
        1..5 | ForEach-Object { (New-DataRestoreName -Kind 'sql-server' -RunId $script:Run) | Should -BeExactly $first }
    }

    It 'gives two kinds of one run two names, and one kind of two runs two names' {
        $kinds = @('sql-server', 'sql-database', 'postgres-server', 'mysql-server', 'cosmos-account', 'aks-cluster', 'aks-staging-storage', 'aks-extension-storage', 'private-endpoint')
        $names = @($kinds | ForEach-Object { New-DataRestoreName -Kind $_ -RunId $script:Run })
        @($names | Select-Object -Unique).Count | Should -Be $kinds.Count
        $runs = @(1..30 | ForEach-Object { 'dr-20261107-{0:x8}' -f ($_ * 40503) })
        $hashes = @($runs | ForEach-Object { (New-DataRestoreName -Kind 'sql-server' -RunId $_).Substring(4) })
        @($hashes | Select-Object -Unique).Count | Should -Be 30
        @($hashes | ForEach-Object { $_.Length } | Select-Object -Unique) | Should -Be @(10)
    }

    It 'hashes the whole run id: ids that differ at one place only, at the front, the middle and the end, give different names' {
        $ids = @('dr-20261107-0a1b2c3d', 'xr-20261107-0a1b2c3d', 'dr-20261108-0a1b2c3d', 'dr-20261107-0a1b2c3e', 'dr-20261107-0a1b2c3d0', 'dr-20261107-0a1b2c3-')
        $names = @($ids | ForEach-Object { New-DataRestoreName -Kind 'postgres-server' -RunId $_ })
        @($names | Select-Object -Unique).Count | Should -Be $ids.Count
    }

    It 'does not hold the run id in the name' {
        (New-DataRestoreName -Kind 'sql-server' -RunId $script:Run) | Should -Not -Match '20261107'
    }

    It 'accepts a run id of 1 and of 40 characters, the longest that Get-ForgeRunTag takes, within every limit' {
        foreach ($kind in @('sql-server', 'cosmos-account', 'aks-staging-storage')) {
            (New-DataRestoreName -Kind $kind -RunId 'a') | Should -MatchExactly '^[a-z0-9-]{3,63}$'
            (New-DataRestoreName -Kind $kind -RunId ('a' * 40)) | Should -MatchExactly '^[a-z0-9-]{3,63}$'
        }
    }

    It 'refuses a run id that is <Why>' -ForEach @(
        @{ Why = 'upper case'; Value = 'DR-20261107-0A1B2C3D' }
        @{ Why = 'longer than 40 characters'; Value = ('a' * 41) }
        @{ Why = 'empty'; Value = '' }
        @{ Why = 'followed by a line feed'; Value = "dr-1`n" }
        @{ Why = 'written with an underscore'; Value = 'dr_1' }
        @{ Why = 'written with a non-ASCII digit'; Value = ('dr-' + [char]0x0661) }
        @{ Why = 'padded with a zero-width space'; Value = ('dr-1' + [char]0x200B) }
        @{ Why = 'starting with a dash'; Value = '-dr-1' }
    ) {
        { New-DataRestoreName -Kind 'sql-server' -RunId $Value } | Should -Throw
    }

    It 'raises the typed DataRestoreKindUnsupported for a kind that is <Why>' -ForEach @(
        @{ Why = 'unknown'; Value = 'redis-server' }
        @{ Why = 'in another letter case'; Value = 'SQL-SERVER' }
        @{ Why = 'padded'; Value = ('sql-server' + [char]0x200B) }
        @{ Why = 'a handler kind that this function does not name'; Value = 'storage-account' }
        @{ Why = 'a shared kind'; Value = 'private-dns-zone' }
    ) {
        $failure = Get-Failure { New-DataRestoreName -Kind $Value -RunId $script:Run }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
    }

    # A typed error names no value of the caller.
    It 'does not quote the kind or the run id that it refuses in the message' {
        $kind = Get-Failure { New-DataRestoreName -Kind 'redis-secret-kind-31' -RunId $script:Run }
        $kind.FullyQualifiedErrorId | Should -Match 'DataRestoreKindUnsupported'
        $kind.Exception.Message | Should -Not -Match 'redis-secret-kind-31'
        $run = Get-Failure { New-DataRestoreName -Kind 'sql-server' -RunId 'Dr-Secret-Upper-88' }
        $run | Should -Not -BeNullOrEmpty
        $run.Exception.Message | Should -Not -Match 'Dr-Secret-Upper-88'
    }
}

Describe 'Resolve-DataRestoreSource' {

    BeforeEach {
        $script:Sql = Get-DataRestoreTestId -Group 'rg-source-db' -Type 'Microsoft.Sql' -Name 'servers/sqlsrc/databases/appdb'
        $script:Mock = New-DataRestoreMock -Route @(@{ Method = 'POST'; Pattern = '/providers/Microsoft\.ResourceGraph/resources$'; Body = @{ data = @(); resultTruncated = 'false' } })
    }

    It 'returns the resource that options.sourceResourceId names, as a pass, without a call' {
        $context = New-Context -Option @{ sourceResourceId = $script:Sql }
        $check = Resolve-DataRestoreSource -Context $context -Options @{ sourceResourceId = $script:Sql } -ResourceType 'Microsoft.Sql/servers/databases'
        $check.state | Should -BeExactly 'pass'
        $check.id | Should -BeExactly 'customer-config'
        $check.reason | Should -BeNullOrEmpty
        $check.resourceId | Should -BeExactly $script:Sql
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
    }

    It 'reads the options from a hashtable and from an object, as the provider gets them' {
        $context = New-Context
        (Resolve-DataRestoreSource -Context $context -Options ([pscustomobject]@{ sourceResourceId = $script:Sql }) -ResourceType 'Microsoft.Sql/servers/databases').resourceId | Should -BeExactly $script:Sql
    }

    It 'asks Resource Graph for the one resource of the type in the production group of the manifest when no option names one' {
        $row = @{ id = $script:Sql; name = 'appdb'; resourceGroup = 'rg-prod-app' }
        Add-DataRestoreRoute -Mock $script:Mock -Route @(@{ Method = 'POST'; Pattern = '/providers/Microsoft\.ResourceGraph/resources$'; Body = @{ data = @($row); resultTruncated = 'false' } })
        $context = New-Context -ProductionGroup 'rg-prod-app'
        $check = Resolve-DataRestoreSource -Context $context -Options @{} -ResourceType 'Microsoft.Sql/servers/databases'
        $check.state | Should -BeExactly 'pass'
        $check.resourceId | Should -BeExactly $script:Sql
        $calls = @(Get-DataRestoreCallLog -Mock $script:Mock)
        $calls.Count | Should -Be 1
        $calls[0].Method | Should -BeExactly 'POST'
        $calls[0].GraphQuery | Should -Match "type =~ 'microsoft\.sql/servers/databases'"
        $calls[0].GraphQuery | Should -Match "resourceGroup =~ 'rg-prod-app'"
        $calls[0].Body['subscriptions'] | Should -Contain $script:Sub
    }

    It 'is unavailable(customer-config) and names the option when Resource Graph finds none' {
        $check = Resolve-DataRestoreSource -Context (New-Context) -Options @{} -ResourceType 'Microsoft.Sql/servers/databases'
        $check.id | Should -BeExactly 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.sourceResourceId'
        $check.PSObject.Properties['resourceId'] | Should -BeNullOrEmpty
    }

    It 'is unavailable(customer-config) and names the option when Resource Graph finds several, or says that it cut the answer' {
        $rows = @(@{ id = $script:Sql; name = 'a' }, @{ id = ($script:Sql + '2'); name = 'b' })
        Add-DataRestoreRoute -Mock $script:Mock -Route @(@{ Method = 'POST'; Pattern = '/providers/Microsoft\.ResourceGraph/resources$'; Body = @{ data = $rows; resultTruncated = 'false' } })
        $check = Resolve-DataRestoreSource -Context (New-Context) -Options @{} -ResourceType 'Microsoft.Sql/servers/databases'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.sourceResourceId'
        Add-DataRestoreRoute -Mock $script:Mock -Route @(@{ Method = 'POST'; Pattern = '/providers/Microsoft\.ResourceGraph/resources$'; Body = @{ data = @($rows[0]); resultTruncated = 'true' } })
        $cut = Resolve-DataRestoreSource -Context (New-Context) -Options @{} -ResourceType 'Microsoft.Sql/servers/databases'
        $cut.state | Should -BeExactly 'unavailable'
    }

    It 'never returns an id inside the twin group: a named source there, and a found one there, are unavailable(customer-config)' {
        $inTwin = Get-DataRestoreTestId -Group $script:TwinRg -Type 'Microsoft.Sql' -Name 'servers/new/databases/copy'
        $named = Resolve-DataRestoreSource -Context (New-Context) -Options @{ sourceResourceId = $inTwin } -ResourceType 'Microsoft.Sql/servers/databases'
        $named.state | Should -BeExactly 'unavailable'
        $named.reason | Should -Match 'options\.sourceResourceId'
        Add-DataRestoreRoute -Mock $script:Mock -Route @(@{ Method = 'POST'; Pattern = '/providers/Microsoft\.ResourceGraph/resources$'; Body = @{ data = @(@{ id = $inTwin; name = 'copy' }); resultTruncated = 'false' } })
        $found = Resolve-DataRestoreSource -Context (New-Context) -Options @{} -ResourceType 'Microsoft.Sql/servers/databases'
        $found.state | Should -BeExactly 'unavailable'
        $upper = Resolve-DataRestoreSource -Context (New-Context) -Options @{ sourceResourceId = $inTwin.ToUpperInvariant() } -ResourceType 'Microsoft.Sql/servers/databases'
        $upper.state | Should -BeExactly 'unavailable'
    }

    It 'is unavailable(customer-config) for an option that is <Why>, and makes no call' -ForEach @(
        @{ Why = 'not a resource id'; Value = 'appdb' }
        @{ Why = 'the id of a resource group'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-db' }
        @{ Why = 'the id of a resource of another type'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-db/providers/Microsoft.Sql/servers/sqlsrc' }
        @{ Why = 'the id of a resource of another provider'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-db/providers/Microsoft.Storage/storageAccounts/st1' }
        @{ Why = 'followed by a query'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-db/providers/Microsoft.Sql/servers/sqlsrc/databases/appdb?x=1' }
        @{ Why = 'a path with a dot segment'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-db/providers/Microsoft.Sql/servers/../servers/sqlsrc/databases/appdb' }
        @{ Why = 'padded with a zero-width space'; Value = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-db/providers/Microsoft.Sql/servers/sqlsrc/databases/appdb' + [char]0x200B) }
        @{ Why = 'a list of two ids'; Value = @('a', 'b') }
        @{ Why = 'a number'; Value = 5 }
    ) {
        $check = Resolve-DataRestoreSource -Context (New-Context) -Options @{ sourceResourceId = $Value } -ResourceType 'Microsoft.Sql/servers/databases'
        $check.id | Should -BeExactly 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.sourceResourceId'
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
    }

    It 'is unavailable(customer-config) and sends no query when the production group is not a resource group name, or is missing' -ForEach @(
        @{ Why = 'a quote'; Group = "rg'; drop" }
        @{ Why = 'a pipe'; Group = 'rg|project x' }
        @{ Why = 'a space'; Group = 'rg prod' }
        @{ Why = 'empty'; Group = '' }
        @{ Why = 'longer than 90 characters'; Group = ('g' * 91) }
        @{ Why = 'a zero-width space'; Group = ('rg-prod' + [char]0x200B) }
    ) {
        $context = New-Context -ProductionGroup 'rg-prod-app'
        $context.Manifest.spec.source.production = $Group
        $check = Resolve-DataRestoreSource -Context $context -Options @{} -ResourceType 'Microsoft.Sql/servers/databases'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'spec\.source\.production'
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
    }

    It 'refuses a resource type that is not a provider and types' -ForEach @(
        @{ Value = "x'; drop" }, @{ Value = 'Microsoft.Sql' }, @{ Value = 'Microsoft.Sql/servers/' }, @{ Value = '/Microsoft.Sql/servers' }, @{ Value = '' }
    ) {
        { Resolve-DataRestoreSource -Context (New-Context) -Options @{} -ResourceType $Value } | Should -Throw
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
    }

    It 'makes only reads: the query is the one POST, and it is the Resource Graph query' {
        [void](Resolve-DataRestoreSource -Context (New-Context) -Options @{} -ResourceType 'Microsoft.DocumentDB/databaseAccounts')
        foreach ($call in @(Get-DataRestoreCallLog -Mock $script:Mock)) {
            $call.Method | Should -BeExactly 'POST'
            $call.Path | Should -Match '/providers/Microsoft\.ResourceGraph/resources$'
        }
    }
}

Describe 'Resolve-RestoreAdminPrincipal' {

    BeforeEach {
        $script:Object = '00000000-0000-0000-0000-00000000000c'
        $script:Mock = New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = '/v1\.0/me$'; Body = @{ id = $script:Object } })
    }

    It 'returns options.adminObjectId when it is set, as a pass, and does not ask who is signed in' {
        $check = Resolve-RestoreAdminPrincipal -Options @{ adminObjectId = '00000000-0000-0000-0000-00000000000e' }
        $check.id | Should -BeExactly 'customer-config'
        $check.state | Should -BeExactly 'pass'
        $check.objectId | Should -BeExactly '00000000-0000-0000-0000-00000000000e'
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
    }

    It 'asks Microsoft Graph for the object id of the signed-in principal when no option names one: one GET of me with the audience of Graph' {
        $check = Resolve-RestoreAdminPrincipal -Options @{}
        $check.state | Should -BeExactly 'pass'
        $check.objectId | Should -BeExactly $script:Object
        $calls = @(Get-DataRestoreCallLog -Mock $script:Mock)
        $calls.Count | Should -Be 1
        $calls[0].Method | Should -BeExactly 'GET'
        $calls[0].Path | Should -BeExactly 'https://graph.microsoft.com/v1.0/me'
        $calls[0].Resource | Should -BeExactly 'https://graph.microsoft.com'
        $calls[0].UriParameter['$select'] | Should -BeExactly 'id'
    }

    It 'treats a null option table like an empty one' {
        (Resolve-RestoreAdminPrincipal -Options $null).objectId | Should -BeExactly $script:Object
    }

    It 'is unavailable(customer-config) and names options.adminObjectId when the option is <Why>' -ForEach @(
        @{ Why = 'not a GUID'; Value = 'not-a-guid' }
        @{ Why = 'the nil GUID'; Value = '00000000-0000-0000-0000-000000000000' }
        @{ Why = 'a GUID with braces'; Value = '{00000000-0000-0000-0000-00000000000e}' }
        @{ Why = 'a GUID followed by a line feed'; Value = "00000000-0000-0000-0000-00000000000e`n" }
        @{ Why = 'a GUID with a zero-width space'; Value = ('00000000-0000-0000-0000-00000000000e' + [char]0x200B) }
        @{ Why = 'a list of two GUIDs'; Value = @('00000000-0000-0000-0000-00000000000e', '00000000-0000-0000-0000-00000000000f') }
        @{ Why = 'a number'; Value = 7 }
    ) {
        $check = Resolve-RestoreAdminPrincipal -Options @{ adminObjectId = $Value }
        $check.id | Should -BeExactly 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.adminObjectId'
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
    }

    It 'is unavailable(customer-config) and names options.adminObjectId when Graph answers <Why>' -ForEach @(
        @{ Why = 'a 403'; Route = @{ Fail = @{ Status = 403; Code = 'Authorization_RequestDenied'; Message = 'sentinel-body-4f9c1e' } } }
        @{ Why = 'a 400 (a service principal has no me)'; Route = @{ Fail = @{ Status = 400; Code = 'BadRequest' } } }
        @{ Why = 'no id'; Route = @{ Body = @{ displayName = 'x' } } }
        @{ Why = 'an id that is not a GUID'; Route = @{ Body = @{ id = 'abc' } } }
        @{ Why = 'a list in the place of the id'; Route = @{ Body = @{ id = @('00000000-0000-0000-0000-00000000000c') } } }
    ) {
        Add-DataRestoreRoute -Mock $script:Mock -Route @(@{ Method = 'GET'; Pattern = '/v1\.0/me$' } + $Route)
        $check = Resolve-RestoreAdminPrincipal -Options @{}
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.adminObjectId'
        $check.reason | Should -Not -Match 'sentinel-body'
    }

    It 'never returns, reads or stores a password: no member of the result is named like one, and Graph is asked for the id only' {
        foreach ($options in @(@{}, @{ adminObjectId = '00000000-0000-0000-0000-00000000000e' }, @{ adminObjectId = 'nope' })) {
            Assert-NoSecretInResult -Result (Resolve-RestoreAdminPrincipal -Options $options)
        }
        foreach ($call in @(Get-DataRestoreCallLog -Mock $script:Mock)) { $call.Method | Should -BeExactly 'GET' }
    }

    # The optional -Context bounds the Graph call by its deadline; a call without it is as it was.
    It 'is unavailable(customer-config) and makes no call to Microsoft Graph when the deadline of the context has passed' {
        $context = New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -DeadlineUtc ([datetime]::UtcNow.AddMinutes(-5))
        $check = Resolve-RestoreAdminPrincipal -Options @{} -Context $context
        $check.id | Should -BeExactly 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.adminObjectId'
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
    }

    It 'asks Microsoft Graph once, bounded by the context, when it is given and its deadline is ahead' {
        $context = New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30))
        $check = Resolve-RestoreAdminPrincipal -Options @{} -Context $context
        $check.state | Should -BeExactly 'pass'
        $check.objectId | Should -BeExactly $script:Object
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 1
    }

    It 'takes options.adminObjectId without a call and without looking at the deadline of the context' {
        $context = New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -DeadlineUtc ([datetime]::UtcNow.AddMinutes(-5))
        $check = Resolve-RestoreAdminPrincipal -Options @{ adminObjectId = '00000000-0000-0000-0000-00000000000e' } -Context $context
        $check.state | Should -BeExactly 'pass'
        $check.objectId | Should -BeExactly '00000000-0000-0000-0000-00000000000e'
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
    }

    It 'still answers a call without -Context, as it was called before' {
        $check = Resolve-RestoreAdminPrincipal -Options @{}
        $check.state | Should -BeExactly 'pass'
        $check.objectId | Should -BeExactly $script:Object
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 1
    }
}

Describe 'Wait-DataRestoreResource' {

    BeforeEach {
        $script:Target = Get-DataRestoreTestId -Group $script:TwinRg -Type 'Microsoft.Sql' -Name 'servers/sql-0a1b2c3d4e'
        $script:Ready = { param($Body) $Body.properties.provisioningState -ceq 'Succeeded' }
        $script:Deadline = [datetime]::UtcNow.AddMinutes(5)
        $script:Pattern = '/servers/sql-0a1b2c3d4e$'
    }

    It 'returns ready once the predicate holds, after the polls that it needed, with the last answer' {
        $mock = New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:Pattern; Sequence = @(@{ properties = @{ provisioningState = 'Creating' } }, @{ properties = @{ provisioningState = 'Creating' } }, @{ properties = @{ provisioningState = 'Succeeded'; fullyQualifiedDomainName = 'x' } }) })
        $result = Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc $script:Deadline -PollSeconds 0
        $result.state | Should -BeExactly 'ready'
        $result.resource.properties.provisioningState | Should -BeExactly 'Succeeded'
        $result.error | Should -BeNullOrEmpty
        $calls = @(Get-DataRestoreCallLog -Mock $mock)
        $calls.Count | Should -Be 3
        foreach ($call in $calls) {
            $call.Method | Should -BeExactly 'GET'
            $call.Path | Should -BeExactly $script:Target
            $call.ApiVersion | Should -BeExactly $script:Api
        }
    }

    It 'gives the predicate the answer, so that a job state can be the condition' {
        [void](New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = '/operations/job-1$'; Sequence = @(@{ properties = @{ status = 'InProgress' } }, @{ properties = @{ status = 'Completed' } }) }))
        $job = Get-DataRestoreTestId -Group $script:TwinRg -Type 'Microsoft.Sql' -Name 'servers/s/databases/d/operations/job-1'
        $result = Wait-DataRestoreResource -ResourceId $job -ApiVersion $script:Api -ReadyWhen { param($Body) $Body.properties.status -ceq 'Completed' } -DeadlineUtc $script:Deadline -PollSeconds 0
        $result.state | Should -BeExactly 'ready'
        $result.resource.properties.status | Should -BeExactly 'Completed'
    }

    It 'returns failed, with a redacted error, when the provisioning state is <State>, and does not throw' -ForEach @(
        @{ State = 'Failed' }, @{ State = 'Canceled' }
    ) {
        [void](New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:Pattern; Body = @{ properties = @{ provisioningState = $State; error = @{ code = 'InternalServerError'; message = 'sentinel-body-4f9c1e' } } } }))
        $result = Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen { $false } -DeadlineUtc $script:Deadline -PollSeconds 0
        $result.state | Should -BeExactly 'failed'
        $result.error | Should -Match $State
        (ConvertTo-Json -InputObject $result -Depth 6) | Should -Not -Match 'sentinel-body'
    }

    It 'returns failed, naming the status and the service code only, when a read fails with <Status>' -ForEach @(
        @{ Status = 403; Code = 'AuthorizationFailed' }, @{ Status = 500; Code = 'InternalServerError' }, @{ Status = 429; Code = 'TooManyRequests' }
    ) {
        [void](New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:Pattern; Fail = @{ Status = $Status; Code = $Code; Message = 'sentinel-body-4f9c1e' } }))
        $result = Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc $script:Deadline -PollSeconds 0
        $result.state | Should -BeExactly 'failed'
        $result.error | Should -Match "$Status"
        $result.error | Should -Match $Code
        (ConvertTo-Json -InputObject $result -Depth 6) | Should -Not -Match 'sentinel-body'
    }

    It 'keeps polling when the resource is not there yet (a 404) and returns ready when it shows up' {
        $mock = New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:Pattern; Sequence = @(@{ Fail = @{ Status = 404; Code = 'ResourceNotFound' } }, @{ Fail = @{ Status = 404; Code = 'ResourceNotFound' } }, @{ properties = @{ provisioningState = 'Succeeded' } }) })
        $result = Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc $script:Deadline -PollSeconds 0
        $result.state | Should -BeExactly 'ready'
        @(Get-DataRestoreCallLog -Mock $mock).Count | Should -Be 3
    }

    It 'returns timeout at the deadline, never throws, and has polled more than once' {
        $mock = New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:Pattern; Body = @{ properties = @{ provisioningState = 'Creating' } } })
        $started = [datetime]::UtcNow
        $result = Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc ([datetime]::UtcNow.AddMilliseconds(700)) -PollSeconds 0.05
        $result.state | Should -BeExactly 'timeout'
        ([datetime]::UtcNow - $started).TotalSeconds | Should -BeLessThan 30
        @(Get-DataRestoreCallLog -Mock $mock).Count | Should -BeGreaterThan 1
        $result.error | Should -Not -BeNullOrEmpty
    }

    It 'returns timeout without a call when the deadline has already passed' {
        $mock = New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:Pattern; Body = @{ properties = @{ provisioningState = 'Succeeded' } } })
        $result = Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1)) -PollSeconds 0
        $result.state | Should -BeExactly 'timeout'
        @(Get-DataRestoreCallLog -Mock $mock).Count | Should -Be 0
    }

    It 'sleeps for the poll interval and no longer, and takes a fraction of a second as well as a deadline years away' {
        [void](New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:Pattern; Sequence = @(@{ properties = @{ provisioningState = 'Creating' } }, @{ properties = @{ provisioningState = 'Succeeded' } }) }))
        $started = [datetime]::UtcNow
        $result = Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc ([datetime]::UtcNow.AddYears(5)) -PollSeconds 0.25
        $result.state | Should -BeExactly 'ready'
        ([datetime]::UtcNow - $started).TotalSeconds | Should -BeGreaterOrEqual 0.2
        ([datetime]::UtcNow - $started).TotalSeconds | Should -BeLessThan 20
    }

    It 'refuses a resource id that is <Why>, a deadline of unspecified kind and a poll interval out of range, before any call' -ForEach @(
        @{ Why = 'not an Azure id'; Value = 'servers/sql' }
        @{ Why = 'followed by a query'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/g/providers/Microsoft.Sql/servers/s?x=1' }
        @{ Why = 'a path with a dot segment'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/g/providers/Microsoft.Sql/servers/../s' }
    ) {
        $mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Body = @{} })
        { Wait-DataRestoreResource -ResourceId $Value -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc $script:Deadline } | Should -Throw
        { Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc ([datetime]::new(2030, 1, 1, 0, 0, 0, [System.DateTimeKind]::Unspecified)) } | Should -Throw
        { Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc $script:Deadline -PollSeconds -1 } | Should -Throw
        @(Get-DataRestoreCallLog -Mock $mock).Count | Should -Be 0
    }

    It 'refuses an api-version that is not a date, which would put a second query parameter into the url' {
        $mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Body = @{} })
        { Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion '2023-08-01&x=1' -ReadyWhen $script:Ready -DeadlineUtc $script:Deadline } | Should -Throw
        { Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion "2023-08-01`n" -ReadyWhen $script:Ready -DeadlineUtc $script:Deadline } | Should -Throw
        @(Get-DataRestoreCallLog -Mock $mock).Count | Should -Be 0
    }

    It 'only reads, and is never a wait for a delete: it holds no call of Invoke-CleanupDelete and no DELETE' {
        $mock = New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:Pattern; Body = @{ properties = @{ provisioningState = 'Succeeded' } } })
        [void](Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc $script:Deadline -PollSeconds 0)
        @(Get-DataRestoreCallLog -Mock $mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $ast = Get-FunctionAst -Name 'Wait-DataRestoreResource'
        @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-CleanupDelete' }, $true)).Count | Should -Be 0
    }

    It 'writes nothing of the answer, the url or the query to any stream' {
        [void](New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:Pattern; Body = @{ properties = @{ provisioningState = 'Failed'; error = @{ message = 'sentinel-body-4f9c1e' } } } }))
        $text = Get-AllStreamText { Wait-DataRestoreResource -ResourceId $script:Target -ApiVersion $script:Api -ReadyWhen $script:Ready -DeadlineUtc $script:Deadline -PollSeconds 0 }
        $text | Should -Not -Match 'sentinel-body'
        $text | Should -Not -Match 'api-version'
    }
}

Describe 'Assert-DataRestoreWriteTarget' {

    BeforeAll {
        $script:Mi = Get-DataRestoreTestId -Group 'rg-mi' -Type 'Microsoft.Sql' -Name 'managedInstances/mi-01'
    }

    It 'passes, and returns nothing, for <Name>' -ForEach @(
        @{ Name = 'a resource of the twin group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/new' }
        @{ Name = 'a child of a resource of the twin group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/new/databases/d' }
        @{ Name = 'the twin group in another letter case'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/RG-FORGE-VTWIN-DR-20261107-0A1B2C3D/providers/Microsoft.Sql/servers/new' }
        @{ Name = 'the literal segments in another letter case'; Id = '/SUBSCRIPTIONS/00000000-0000-0000-0000-000000000000/RESOURCEGROUPS/rg-forge-vtwin-dr-20261107-0a1b2c3d/PROVIDERS/Microsoft.Sql/servers/new' }
    ) {
        $result = Assert-DataRestoreWriteTarget -Context (New-Context) -ResourceId $Id
        $result | Should -BeNullOrEmpty
    }

    It 'compares the subscription without regard to letter case' {
        $context = New-Context -Subscription '00000000-0000-0000-0000-00000000000a'
        { Assert-DataRestoreWriteTarget -Context $context -ResourceId "/subscriptions/00000000-0000-0000-0000-00000000000A/resourceGroups/$script:TwinRg/providers/Microsoft.Sql/servers/new" } | Should -Not -Throw
    }

    It 'raises the typed DataRestoreWriteRefused with the reason <Reason> for <Name>' -ForEach @(
        @{ Name = 'the source CELL group'; Reason = 'source-protected'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-cell-src/providers/Microsoft.Sql/servers/s' }
        @{ Name = 'the source CELL group in another letter case'; Reason = 'source-protected'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/RG-FORGE-CELL-SRC/providers/Microsoft.Sql/servers/s' }
        @{ Name = 'the production group of the manifest'; Reason = 'source-protected'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-app/providers/Microsoft.Sql/servers/s' }
        @{ Name = 'a group that is not the twin group'; Reason = 'outside-twin-group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-someone-else/providers/Microsoft.Sql/servers/s' }
        @{ Name = 'a group that only starts like the twin group'; Reason = 'outside-twin-group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d-evil/providers/Microsoft.Sql/servers/s' }
        @{ Name = 'a group that is a prefix of the twin group'; Reason = 'outside-twin-group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3/providers/Microsoft.Sql/servers/s' }
        @{ Name = 'the twin group of another subscription'; Reason = 'outside-twin-subscription'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/s' }
        @{ Name = 'the id of the twin group itself'; Reason = 'group-level'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d' }
        @{ Name = 'the id of the source CELL group'; Reason = 'group-level'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-cell-src' }
        @{ Name = 'the id of a subscription'; Reason = 'group-level'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000' }
        @{ Name = 'an id that is not an Azure id'; Reason = 'invalid-id'; Id = 'rg-forge-vtwin-dr-20261107-0a1b2c3d' }
        @{ Name = 'an id with a dot segment that leaves the group'; Reason = 'invalid-id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/../../../rg-prod-app/providers/Microsoft.Sql/servers/s' }
        @{ Name = 'an id with a query'; Reason = 'invalid-id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/s?x=1' }
        @{ Name = 'an id with a trailing slash'; Reason = 'invalid-id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/s/' }
        @{ Name = 'an id with a zero-width space in the group'; Reason = 'invalid-id'; Id = ("/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d" + [char]0x200B + "/providers/Microsoft.Sql/servers/s") }
        @{ Name = 'an id with a space'; Reason = 'invalid-id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/a b' }
        @{ Name = 'an id with a backslash'; Reason = 'invalid-id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/a\b' }
    ) {
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context (New-Context) -ResourceId $Id }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
        $failure.Exception.Reason | Should -BeExactly $Reason
    }

    It 'refuses the group of the source resource that options.sourceResourceId names, though it is not the CELL group or the production group' {
        $source = Get-DataRestoreTestId -Group 'rg-source-db' -Type 'Microsoft.Sql' -Name 'servers/sqlsrc/databases/appdb'
        $context = New-Context -Option @{ sourceResourceId = $source }
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context $context -ResourceId (Get-DataRestoreTestId -Group 'rg-source-db' -Type 'Microsoft.Sql' -Name 'servers/other') }
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'source-protected'
        { Assert-DataRestoreWriteTarget -Context $context -ResourceId "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Sql/servers/new" } | Should -Not -Throw
    }

    It 'passes a database of the managed instance that the manifest names, in the twin subscription: the one named exception' -ForEach @(
        @{ Name = 'the database'; Suffix = '/databases/restored_db' }
        @{ Name = 'the database in another letter case'; Suffix = '/DATABASES/Restored_DB' }
    ) {
        $context = New-Context -Option @{ targetManagedInstanceId = $script:Mi }
        { Assert-DataRestoreWriteTarget -Context $context -ResourceId ($script:Mi + $Suffix) } | Should -Not -Throw
    }

    # The twin group of a context that is also one of the three protected groups (a mistake of an operator or of a manifest) is never a place to write.
    It 'refuses a write into the twin group when the twin group is also <Name>, with the reason source-protected' -ForEach @(
        @{ Name = 'the source CELL group'; Which = 'cell' }
        @{ Name = 'the production group of the manifest'; Which = 'production' }
        @{ Name = 'the group of options.sourceResourceId'; Which = 'source' }
    ) {
        $inTwin = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Sql/servers"
        $context = switch ($Which) {
            'cell' { $changed = New-Context; $changed.SourceCellRg = $script:TwinRg; $changed }
            'production' { New-Context -ProductionGroup $script:TwinRg }
            'source' { New-Context -Option @{ sourceResourceId = ($inTwin + '/src') } }
        }
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context $context -ResourceId ($inTwin + '/new') }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'source-protected'
    }

    # Every compare of a subscription, a group or an instance name is ordinal, so a name that differs from a
    # protected name only by a character that the culture ignores is another name, and an id that holds one is never a pass.
    It 'refuses an id whose <Name> differs from the name it must not equal only by a character that the culture ignores' -ForEach @(
        @{ Name = 'subscription segment, a zero-width space'; Which = 'subscription'; Mark = 0x200B }
        @{ Name = 'subscription segment, a soft hyphen'; Which = 'subscription'; Mark = 0x00AD }
        @{ Name = 'source CELL group, a zero-width space'; Which = 'cell'; Mark = 0x200B }
        @{ Name = 'source CELL group, a soft hyphen'; Which = 'cell'; Mark = 0x00AD }
        @{ Name = 'production group, a zero-width space'; Which = 'production'; Mark = 0x200B }
        @{ Name = 'production group, a soft hyphen'; Which = 'production'; Mark = 0x00AD }
        @{ Name = 'group of options.sourceResourceId, a zero-width space'; Which = 'source'; Mark = 0x200B }
        @{ Name = 'group of options.sourceResourceId, a soft hyphen'; Which = 'source'; Mark = 0x00AD }
    ) {
        $invisible = [string][char]$Mark
        $context = New-Context -Option @{ sourceResourceId = "/subscriptions/$script:Sub/resourceGroups/rg-source-db/providers/Microsoft.Sql/servers/src" }
        $id = switch ($Which) {
            'subscription' { "/subscriptions/$script:Sub$invisible/resourceGroups/$script:TwinRg/providers/Microsoft.Sql/servers/new" }
            'cell' { "/subscriptions/$script:Sub/resourceGroups/rg-forge-cell-$invisible" + 'src/providers/Microsoft.Sql/servers/new' }
            'production' { "/subscriptions/$script:Sub/resourceGroups/rg-prod-$invisible" + 'app/providers/Microsoft.Sql/servers/new' }
            'source' { "/subscriptions/$script:Sub/resourceGroups/rg-source-$invisible" + 'db/providers/Microsoft.Sql/servers/new' }
        }
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context $context -ResourceId $id }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
        $failure.Exception.Reason | Should -BeIn @('invalid-id', 'source-protected')
    }

    It 'refuses a database of an instance whose name differs from the named instance only by <Name>, whichever of the two holds it: <Side>' -ForEach @(
        @{ Name = 'a zero-width space'; Mark = 0x200B; Side = 'the option' }
        @{ Name = 'a soft hyphen'; Mark = 0x00AD; Side = 'the option' }
        @{ Name = 'a zero-width space'; Mark = 0x200B; Side = 'the id' }
        @{ Name = 'a soft hyphen'; Mark = 0x00AD; Side = 'the id' }
    ) {
        $marked = Get-DataRestoreTestId -Group 'rg-mi' -Type 'Microsoft.Sql' -Name ('managedInstances/mi-' + [char]$Mark + '01')
        $named = $(if ($Side -ceq 'the option') { $marked } else { $script:Mi })
        $given = $(if ($Side -ceq 'the option') { $script:Mi } else { $marked })
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context (New-Context -Option @{ targetManagedInstanceId = $named }) -ResourceId ($given + '/databases/d') }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
        $failure.Exception.Reason | Should -BeIn @('invalid-id', 'outside-twin-group')
    }

    # The production group is the same group in another letter case (Azure compares group names without regard to case).
    It 'refuses the production group of the manifest in another letter case, with the reason source-protected' -ForEach @(
        @{ Group = 'RG-PROD-APP' }, @{ Group = 'Rg-Prod-App' }
    ) {
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context (New-Context) -ResourceId "/subscriptions/$script:Sub/resourceGroups/$Group/providers/Microsoft.Sql/servers/s" }
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'source-protected'
    }

    It 'passes the instance that is named in another letter case' {
        $context = New-Context -Option @{ targetManagedInstanceId = $script:Mi.ToUpperInvariant().Replace('/SUBSCRIPTIONS/', '/subscriptions/') }
        { Assert-DataRestoreWriteTarget -Context $context -ResourceId ($script:Mi + '/databases/d') } | Should -Not -Throw
    }

    It 'refuses everything else next to the named instance: <Name>' -ForEach @(
        @{ Name = 'the instance itself'; Path = '' }
        @{ Name = 'a setting below the database'; Path = '/databases/d/backupShortTermRetentionPolicies/default' }
        @{ Name = 'an administrator of the instance'; Path = '/administrators/ActiveDirectory' }
        @{ Name = 'a database of another instance whose name starts like it'; Path = '-2/databases/d' }
        @{ Name = 'the databases collection'; Path = '/databases' }
    ) {
        $context = New-Context -Option @{ targetManagedInstanceId = $script:Mi }
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context $context -ResourceId ($script:Mi + $Path) }
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'outside-twin-group'
    }

    It 'refuses a database of an instance that the manifest does not name, and of a named instance that lies in a protected group or in another subscription' {
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context (New-Context) -ResourceId ($script:Mi + '/databases/d') }
        $failure.Exception.Reason | Should -BeExactly 'outside-twin-group'
        $protected = Get-DataRestoreTestId -Group 'rg-prod-app' -Type 'Microsoft.Sql' -Name 'managedInstances/mi-prod'
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context (New-Context -Option @{ targetManagedInstanceId = $protected }) -ResourceId ($protected + '/databases/d') }
        $failure.Exception.Reason | Should -BeExactly 'source-protected'
        $foreign = Get-DataRestoreTestId -Subscription '00000000-0000-0000-0000-000000000003' -Group 'rg-mi' -Type 'Microsoft.Sql' -Name 'managedInstances/mi-01'
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context (New-Context -Option @{ targetManagedInstanceId = $foreign }) -ResourceId ($foreign + '/databases/d') }
        $failure.Exception.Reason | Should -BeExactly 'outside-twin-subscription'
    }

    It 'does not take a named server for a named managed instance' {
        $server = Get-DataRestoreTestId -Group 'rg-mi' -Type 'Microsoft.Sql' -Name 'servers/sql-01'
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context (New-Context -Option @{ targetManagedInstanceId = $server }) -ResourceId ($server + '/databases/d') }
        $failure.Exception.Reason | Should -BeExactly 'outside-twin-group'
    }

    It 'names no value of the id in the message' {
        $failure = Get-Failure { Assert-DataRestoreWriteTarget -Context (New-Context) -ResourceId '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-secret-group-77/providers/Microsoft.Sql/servers/s' }
        $failure.Exception.Message | Should -Not -Match 'rg-secret-group-77'
    }

    It 'reads no Azure: it decides from the context and the id' {
        $mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Body = @{} })
        [void](Get-Failure { Assert-DataRestoreWriteTarget -Context (New-Context) -ResourceId "/subscriptions/$script:Sub/resourceGroups/rg-x/providers/Microsoft.Sql/servers/s" })
        Assert-DataRestoreWriteTarget -Context (New-Context) -ResourceId "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Sql/servers/s"
        @(Get-DataRestoreCallLog -Mock $mock).Count | Should -Be 0
    }
}

Describe 'Test-DataRestoreRunProvenance' {

    BeforeEach {
        $script:Server = Get-DataRestoreTestId -Group $script:TwinRg -Type 'Microsoft.Sql' -Name 'servers/sql-0a1b2c3d4e'
        $script:TagsPattern = '/servers/sql-0a1b2c3d4e/providers/Microsoft\.Resources/tags/default$'
        $script:Context = New-Context
    }

    Context 'over the REST of the real Test-RunTagProvenance (the tag proof of the stage-module framework)' {

        It 'proves a resource that carries the drillId of this run, and answers with { exists, proven, reason } as the stage-module framework does' {
            $mock = New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:TagsPattern; Body = (Get-DataRestoreTagsBody -Tag @{ drillId = $script:Run; 'forge-drill-id' = $script:Run }) })
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $script:Context
            $verdict.exists | Should -BeTrue
            $verdict.proven | Should -BeTrue
            $verdict.reason | Should -BeNullOrEmpty
            $calls = @(Get-DataRestoreCallLog -Mock $mock)
            $calls.Count | Should -Be 1
            $calls[0].Method | Should -BeExactly 'GET'
            $calls[0].Path | Should -BeExactly ($script:Server + '/providers/Microsoft.Resources/tags/default')
        }

        It 'does not prove a resource whose tag is <Why>: proven false with the reason of the stage-module framework, and never proven true' -ForEach @(
            @{ Why = 'the drillId of another run'; Tags = @{ drillId = 'dr-20261107-ffffffff' }; Reason = 'tag-mismatch' }
            @{ Why = 'the drillId in another letter case'; Tags = @{ drillId = 'DR-20261107-0A1B2C3D' }; Reason = 'tag-mismatch' }
            @{ Why = 'the drillId followed by a zero-width space'; Tags = @{ drillId = ('dr-20261107-0a1b2c3d' + [char]0x200B) }; Reason = 'tag-mismatch' }
            @{ Why = 'the drillId with a soft hyphen inside it'; Tags = @{ drillId = ('dr-2026' + [char]0x00AD + '1107-0a1b2c3d') }; Reason = 'tag-mismatch' }
            @{ Why = 'only the forge-drill-id of this run'; Tags = @{ 'forge-drill-id' = 'dr-20261107-0a1b2c3d' }; Reason = 'not-tagged' }
            @{ Why = 'other tags only'; Tags = @{ owner = 'a'; env = 'dev' }; Reason = 'not-tagged' }
            @{ Why = 'an empty tag set'; Tags = @{}; Reason = 'not-tagged' }
            @{ Why = 'no tag set at all'; Tags = 'none'; Reason = 'not-tagged' }
        ) {
            $tagSet = $(if ($Tags -is [hashtable]) { $Tags } else { $null })
            [void](New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:TagsPattern; Body = (Get-DataRestoreTagsBody -Tag $tagSet) }))
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $script:Context
            $verdict.exists | Should -BeTrue
            $verdict.proven | Should -BeFalse
            $verdict.reason | Should -BeExactly $Reason
        }

        It 'reports a missing resource as { exists: false, proven: false, reason: not-found }' {
            [void](New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:TagsPattern; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $script:Context
            $verdict.exists | Should -BeFalse
            $verdict.proven | Should -BeFalse
            $verdict.reason | Should -BeExactly 'not-found'
        }

        It 'gives proven false and a token reason, and does not throw, when the tag read fails with <Why>' -ForEach @(
            @{ Why = 'a 403'; Route = @{ Fail = @{ Status = 403; Code = 'AuthorizationFailed'; Message = 'sentinel-body-4f9c1e' } } }
            @{ Why = 'a 500'; Route = @{ Fail = @{ Status = 500; Code = 'InternalServerError'; Message = 'sentinel-body-4f9c1e' } } }
            @{ Why = 'a 429'; Route = @{ Fail = @{ Status = 429; Code = 'TooManyRequests' } } }
            @{ Why = 'an answer with no status that the wrapper can read'; Route = @{ Fail = @{ Status = $null; Code = '' } } }
        ) {
            [void](New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:TagsPattern } + $Route))
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $script:Context
            $verdict.exists | Should -BeTrue
            $verdict.proven | Should -BeFalse
            $verdict.reason | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}$'
            (ConvertTo-Json -InputObject $verdict -Depth 4) | Should -Not -Match 'sentinel-body'
        }

        It 'gives proven false, and does not throw, when the deadline of the context has passed before the read (a timeout)' {
            $mock = New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = $script:TagsPattern; Body = (Get-DataRestoreTagsBody -Tag @{ drillId = $script:Run }) })
            $late = New-Context
            $late.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5)
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $late
            $verdict.exists | Should -BeTrue
            $verdict.proven | Should -BeFalse
            @(Get-DataRestoreCallLog -Mock $mock).Count | Should -Be 0
        }

        It 'proves the six kinds that carry a tag by the same one read: <Kind>' -ForEach @(
            @{ Kind = 'sql-server'; Type = 'Microsoft.Sql'; Name = 'servers/sql-0a1b2c3d4e' }
            @{ Kind = 'sql-database'; Type = 'Microsoft.Sql'; Name = 'servers/sql-0a1b2c3d4e/databases/appdb' }
            @{ Kind = 'postgres-server'; Type = 'Microsoft.DBforPostgreSQL'; Name = 'flexibleServers/psql-0a1b2c3d4e' }
            @{ Kind = 'mysql-server'; Type = 'Microsoft.DBforMySQL'; Name = 'flexibleServers/mysql-0a1b2c3d4e' }
            @{ Kind = 'cosmos-account'; Type = 'Microsoft.DocumentDB'; Name = 'databaseAccounts/cosmos-0a1b2c3d4e' }
            @{ Kind = 'aks-cluster'; Type = 'Microsoft.ContainerService'; Name = 'managedClusters/aks-0a1b2c3d4e' }
        ) {
            $id = Get-DataRestoreTestId -Group $script:TwinRg -Type $Type -Name $Name
            $mock = New-DataRestoreMock -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Resources/tags/default$'; Body = (Get-DataRestoreTagsBody -Tag @{ drillId = $script:Run }) })
            (Test-DataRestoreRunProvenance -Ref (New-Ref -Kind $Kind -Id $id) -Context $script:Context).proven | Should -BeTrue
            @(Get-DataRestoreCallLog -Mock $mock).Count | Should -Be 1
        }
    }

    Context 'the containment that the wrapper adds before it asks the stage-module framework' {

        BeforeEach {
            Mock Test-RunTagProvenance -ModuleName DataServiceRestore.Common { throw 'unexpected Test-RunTagProvenance call' }
            $script:Mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Body = (Get-DataRestoreTagsBody -Tag @{ drillId = $script:Run }) })
        }

        It 'does not read a ref in <Name>: no call, and { exists: true, proven: false, reason: <Reason> }, so the executor reports it and never skips it' -ForEach @(
            @{ Name = 'the source CELL group'; Reason = 'source-protected'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-cell-src/providers/Microsoft.Sql/servers/s' }
            @{ Name = 'the production group'; Reason = 'source-protected'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-app/providers/Microsoft.Sql/servers/s' }
            @{ Name = 'another group'; Reason = 'outside-twin-group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-else/providers/Microsoft.Sql/servers/s' }
            @{ Name = 'another subscription'; Reason = 'outside-twin-subscription'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/s' }
            @{ Name = 'the twin group itself (a group-level id)'; Reason = 'group-level'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d' }
            @{ Name = 'a malformed id'; Reason = 'invalid-id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/s?x=1' }
        ) {
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $Id) -Context (New-Context)
            $verdict.exists | Should -BeTrue
            $verdict.proven | Should -BeFalse
            $verdict.reason | Should -BeExactly $Reason
            @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
            Should -Invoke -CommandName Test-RunTagProvenance -ModuleName DataServiceRestore.Common -Times 0 -Exactly
        }

        It 'reads a ref in the twin group and a database of the named managed instance, one call each, through the stage-module framework' {
            Mock Test-RunTagProvenance -ModuleName DataServiceRestore.Common { [pscustomobject]@{ exists = $true; proven = $true; reason = $null } }
            $mi = Get-DataRestoreTestId -Group 'rg-mi' -Type 'Microsoft.Sql' -Name 'managedInstances/mi-01'
            $context = New-Context -Option @{ targetManagedInstanceId = $mi }
            (Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $context).proven | Should -BeTrue
            (Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-database' -Id ($mi + '/databases/d')) -Context $context).proven | Should -BeTrue
            Should -Invoke -CommandName Test-RunTagProvenance -ModuleName DataServiceRestore.Common -Times 2 -Exactly
        }

        It 'never throws for a refused ref, whatever its shape: a ref with no resourceId, or with a list in its place, is not proven' {
            $verdict = Test-DataRestoreRunProvenance -Ref ([pscustomobject]@{ kind = 'sql-server'; createdByRunId = $script:Run }) -Context (New-Context)
            $verdict.proven | Should -BeFalse
            $list = Test-DataRestoreRunProvenance -Ref ([pscustomobject]@{ kind = 'sql-server'; resourceId = @($script:Server); createdByRunId = $script:Run }) -Context (New-Context)
            $list.proven | Should -BeFalse
            Should -Invoke -CommandName Test-RunTagProvenance -ModuleName DataServiceRestore.Common -Times 0 -Exactly
        }
    }

    Context 'the mapping of what the stage-module framework answers or throws, with Test-RunTagProvenance mocked' {

        BeforeEach {
            $script:Answer = $null
            $script:Throw = $null
            Mock Test-RunTagProvenance -ModuleName DataServiceRestore.Common {
                if ($null -ne $script:Throw) { throw $script:Throw }
                $script:Answer
            }
            $script:Mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Body = @{} })
        }

        It 'passes a verdict through unchanged: <Name>' -ForEach @(
            @{ Name = 'of this run'; Verdict = [pscustomobject]@{ exists = $true; proven = $true; reason = $null }; Proven = $true; Exists = $true }
            @{ Name = 'another run'; Verdict = [pscustomobject]@{ exists = $true; proven = $false; reason = 'tag-mismatch' }; Proven = $false; Exists = $true }
            @{ Name = 'missing'; Verdict = [pscustomobject]@{ exists = $false; proven = $false; reason = 'not-found' }; Proven = $false; Exists = $false }
        ) {
            $script:Answer = $Verdict
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $script:Context
            $verdict.exists | Should -Be $Exists
            $verdict.proven | Should -Be $Proven
            $verdict.reason | Should -Be $Verdict.reason
        }

        It 'keeps operatorManaged and the reason of the verdict' {
            $script:Answer = [pscustomobject]@{ exists = $true; proven = $true; operatorManaged = $true; reason = 'operator-managed' }
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $script:Context
            $verdict.operatorManaged | Should -BeTrue
            $verdict.reason | Should -BeExactly 'operator-managed'
        }

        It 'asks the stage-module framework with the ref and the context that it was given, once' {
            $script:Answer = [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
            $ref = New-Ref -Kind 'sql-server' -Id $script:Server
            [void](Test-DataRestoreRunProvenance -Ref $ref -Context $script:Context)
            Should -Invoke -CommandName Test-RunTagProvenance -ModuleName DataServiceRestore.Common -Times 1 -Exactly
        }

        It 'turns a negative verdict that is thrown as <Why> into proven false with a token reason, and never into proven true' -ForEach @(
            @{ Why = 'a typed not-proven error'; Make = { [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('sentinel-body-4f9c1e https://x/y?sig=abc'), 'RunTagNotProven', [System.Management.Automation.ErrorCategory]::InvalidResult, $null) } }
            @{ Why = 'an untyped error'; Make = { [System.InvalidOperationException]::new('sentinel-body-4f9c1e Bearer abcdefghijklmnop') } }
            @{ Why = 'a plain text'; Make = { 'sentinel-body-4f9c1e' } }
            @{ Why = 'an error of the Azure wrapper'; Make = { [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('sentinel-body-4f9c1e'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) } }
        ) {
            $script:Throw = & $Make
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $script:Context
            $verdict.exists | Should -BeTrue
            $verdict.proven | Should -BeFalse
            $verdict.reason | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}$'
            $json = ConvertTo-Json -InputObject $verdict -Depth 4
            $json | Should -Not -Match 'sentinel-body'
            $json | Should -Not -Match 'sig=abc|Bearer'
        }

        It 'never turns <Why> into proven true' -ForEach @(
            @{ Why = 'no answer'; Value = 'NULL' }
            @{ Why = 'a text'; Value = 'proven' }
            @{ Why = 'a number'; Value = 1 }
            @{ Why = 'two verdicts'; Value = @([pscustomobject]@{ exists = $true; proven = $true }, [pscustomobject]@{ exists = $true; proven = $true }) }
            @{ Why = 'a verdict whose proven is the text true'; Value = [pscustomobject]@{ exists = $true; proven = 'true' } }
            @{ Why = 'a verdict with no exists'; Value = [pscustomobject]@{ proven = $true } }
            @{ Why = 'a verdict with no proven for a resource that exists'; Value = [pscustomobject]@{ exists = $true } }
            @{ Why = 'a verdict of a resource that does not exist and is proven'; Value = [pscustomobject]@{ exists = $false; proven = $true } }
        ) {
            $script:Answer = $(if ($Value -is [string] -and $Value -ceq 'NULL') { $null } else { $Value })
            $verdict = Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $script:Context
            $verdict.proven | Should -BeFalse
        }

        It 'does not read, compare or call anything of its own: no call of Azure beyond what the stage-module framework makes' {
            $script:Answer = [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
            [void](Test-DataRestoreRunProvenance -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -Context $script:Context)
            @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
        }
    }
}

Describe 'Invoke-DataRestoreArmDelete' {

    BeforeDiscovery {
        # The rows are data of the tests, so they are built at discovery; a test reads the row, never this variable.
        $script:Refusals = @(
            @{ Name = 'a group-level id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d' }
            @{ Name = 'a subscription-level id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000' }
            @{ Name = 'an id in the source CELL group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-cell-src/providers/Microsoft.Sql/servers/s' }
            @{ Name = 'an id in the production group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-app/providers/Microsoft.Sql/servers/s' }
            @{ Name = 'an id outside the twin group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-else/providers/Microsoft.Sql/servers/s' }
            @{ Name = 'an id in another subscription'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/s' }
            @{ Name = 'an untagged resource of the twin group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/untagged' }
            @{ Name = 'a resource of another run in the twin group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Sql/servers/otherrun' }
        )
    }

    BeforeAll {
        $script:DeleteApi = '2023-08-01'
    }

    BeforeEach {
        $script:Deleted = [System.Collections.Generic.List[hashtable]]::new()
        $deleted = $script:Deleted
        # The mock has its own param block: a closure (GetNewClosure) is not run in the scope of the mocked command, so the parameters are not variables in it.
        Mock Invoke-CleanupDelete -ModuleName DataServiceRestore.Common ({ param($ResourceId, $ApiVersion, $Context) $deleted.Add(@{ ResourceId = $ResourceId; ApiVersion = $ApiVersion; Context = $Context }); [pscustomobject]@{ state = 'removed'; reason = 'deleted' } }.GetNewClosure())
        $script:Server = Get-DataRestoreTestId -Group $script:TwinRg -Type 'Microsoft.Sql' -Name 'servers/sql-0a1b2c3d4e'
        $script:Context = New-Context
        # The one read of the stage-module framework: a resource whose name says untagged or otherrun carries no run tag or another run's; every other one carries this run's.
        $script:Mock = New-DataRestoreMock -Route @(
            @{ Method = 'GET'; Pattern = '/servers/untagged/providers/Microsoft\.Resources/tags/default$'; Body = (Get-DataRestoreTagsBody -Tag @{ owner = 'a' }) }
            @{ Method = 'GET'; Pattern = '/servers/otherrun/providers/Microsoft\.Resources/tags/default$'; Body = (Get-DataRestoreTagsBody -Tag @{ drillId = 'dr-20261107-ffffffff' }) }
            @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Resources/tags/default$'; Body = (Get-DataRestoreTagsBody -Tag @{ drillId = $script:Run }) }
        )
    }

    It 'sends nothing itself and makes one call, to Invoke-CleanupDelete, with the id of the ref, the api-version and the context unchanged, for a resource that is proven this run''s' {
        $outcome = Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false
        $script:Deleted.Count | Should -Be 1
        $script:Deleted[0].ResourceId | Should -BeExactly $script:Server
        $script:Deleted[0].ApiVersion | Should -BeExactly $script:DeleteApi
        [object]::ReferenceEquals($script:Deleted[0].Context, $script:Context) | Should -BeTrue
        $outcome.state | Should -BeExactly 'removed'
        $outcome.reason | Should -BeExactly 'deleted'
        @(Get-DataRestoreCallLog -Mock $script:Mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'returns the outcome of Invoke-CleanupDelete as { state, reason }: <State> with <Reason>' -ForEach @(
        @{ State = 'removed'; Reason = 'deleted' }, @{ State = 'skipped'; Reason = 'not-found' }
    ) {
        Mock Invoke-CleanupDelete -ModuleName DataServiceRestore.Common ({ [pscustomobject]@{ state = $State; reason = $Reason } }.GetNewClosure())
        $outcome = Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false
        $outcome.state | Should -BeExactly $State
        $outcome.reason | Should -BeExactly $Reason
    }

    It 'checks the proof of the run before the call, through the one read of the stage-module framework, and the read comes first' {
        [void](Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false)
        $reads = @(Get-DataRestoreCallLog -Mock $script:Mock)
        $reads.Count | Should -Be 1
        $reads[0].Path | Should -BeExactly ($script:Server + '/providers/Microsoft.Resources/tags/default')
    }

    It 'returns { skipped, not-found } for a missing resource without a call to Invoke-CleanupDelete' {
        Add-DataRestoreRoute -Mock $script:Mock -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Resources/tags/default$'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } })
        $outcome = Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false
        $outcome.state | Should -BeExactly 'skipped'
        $outcome.reason | Should -BeExactly 'not-found'
        $script:Deleted.Count | Should -Be 0
    }

    It 'refuses <Name> with a typed error before Invoke-CleanupDelete: the mock is never reached' -ForEach $script:Refusals {
        $failure = Get-Failure { Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $Id) -ApiVersion $script:DeleteApi -Context (New-Context) -Confirm:$false }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused|DataRestoreNotProven'
        $script:Deleted.Count | Should -Be 0
        Should -Invoke -CommandName Invoke-CleanupDelete -ModuleName DataServiceRestore.Common -Times 0 -Exactly
    }

    It 'refuses an untagged resource and another run''s resource with DataRestoreNotProven, after the read' -ForEach @(
        @{ Tags = @{ owner = 'a' } }, @{ Tags = @{ drillId = 'dr-20261107-ffffffff' } }, @{ Tags = @{ drillId = ('dr-20261107-0a1b2c3d' + [char]0x200B) } }
    ) {
        Add-DataRestoreRoute -Mock $script:Mock -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Resources/tags/default$'; Body = (Get-DataRestoreTagsBody -Tag $Tags) })
        $failure = Get-Failure { Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false }
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreNotProven'
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 1
        $script:Deleted.Count | Should -Be 0
    }

    It 'refuses a resource whose proof cannot be read (a 403) and does not delete it' {
        Add-DataRestoreRoute -Mock $script:Mock -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Resources/tags/default$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } })
        $failure = Get-Failure { Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false }
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreNotProven'
        $script:Deleted.Count | Should -Be 0
    }

    It 'makes no call at all under -WhatIf, not even a read, and does not reach Invoke-CleanupDelete' {
        $outcome = Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -ApiVersion $script:DeleteApi -Context $script:Context -WhatIf
        $outcome | Should -BeNullOrEmpty
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
        $script:Deleted.Count | Should -Be 0
    }

    It 'still refuses a group-level id under -WhatIf: the containment is checked first' {
        $failure = Get-Failure { Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg") -ApiVersion $script:DeleteApi -Context $script:Context -WhatIf }
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
    }

    It 'lets the typed errors of Invoke-CleanupDelete reach the caller unchanged: the same error id, and the very exception' -ForEach @(
        @{ Id = 'CleanupDeleteRefused' }, @{ Id = 'CleanupDeleteFailed' }, @{ Id = 'SomethingElseEntirely' }
    ) {
        $thrown = [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('from the delete'), $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        Mock Invoke-CleanupDelete -ModuleName DataServiceRestore.Common ({ throw $thrown }.GetNewClosure())
        $failure = Get-Failure { Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false }
        $failure.FullyQualifiedErrorId | Should -Match $Id
        [object]::ReferenceEquals($failure.Exception, $thrown.Exception) | Should -BeTrue
        Should -Invoke -CommandName Invoke-CleanupDelete -ModuleName DataServiceRestore.Common -Times 1 -Exactly
    }

    It 'does not retry, wait or catch: a failing Invoke-CleanupDelete is called once' {
        Mock Invoke-CleanupDelete -ModuleName DataServiceRestore.Common { throw 'the delete failed' }
        $started = [datetime]::UtcNow
        [void](Get-Failure { Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $script:Server) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false })
        Should -Invoke -CommandName Invoke-CleanupDelete -ModuleName DataServiceRestore.Common -Times 1 -Exactly
        ([datetime]::UtcNow - $started).TotalSeconds | Should -BeLessThan 20
    }

    It 'deletes a database of the managed instance that the manifest names, the one named exception, through the same one call' {
        $mi = Get-DataRestoreTestId -Group 'rg-mi' -Type 'Microsoft.Sql' -Name 'managedInstances/mi-01'
        $context = New-Context -Option @{ targetManagedInstanceId = $mi }
        $outcome = Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-database' -Id ($mi + '/databases/d')) -ApiVersion $script:DeleteApi -Context $context -Confirm:$false
        $outcome.state | Should -BeExactly 'removed'
        $script:Deleted.Count | Should -Be 1
        $script:Deleted[0].ResourceId | Should -BeExactly ($mi + '/databases/d')
        $refused = Get-Failure { Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $mi) -ApiVersion $script:DeleteApi -Context $context -Confirm:$false }
        $refused.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
        $script:Deleted.Count | Should -Be 1
    }

    # A ref deletes what its kind says and nothing else, whatever carries the tag of this run (the default route of the fake gives every id this run's tag,
    # so that the type of the id is the only thing that can stop these).
    It 'refuses a ref of the kind <Kind> whose id is <Name>, with DataRestoreWriteRefused and the reason kind-mismatch, before any read and any call' -ForEach @(
        @{ Kind = 'sql-server'; Name = 'a virtual network'; Path = 'Microsoft.Network/virtualNetworks/vnet-forge-twin' }
        @{ Kind = 'sql-server'; Name = 'a database of a server'; Path = 'Microsoft.Sql/servers/sql-0a1b2c3d4e/databases/appdb' }
        @{ Kind = 'sql-database'; Name = 'a server'; Path = 'Microsoft.Sql/servers/sql-0a1b2c3d4e' }
        @{ Kind = 'postgres-server'; Name = 'a MySQL flexible server'; Path = 'Microsoft.DBforMySQL/flexibleServers/mysql-0a1b2c3d4e' }
        @{ Kind = 'mysql-server'; Name = 'a PostgreSQL flexible server'; Path = 'Microsoft.DBforPostgreSQL/flexibleServers/psql-0a1b2c3d4e' }
        @{ Kind = 'cosmos-account'; Name = 'a storage account'; Path = 'Microsoft.Storage/storageAccounts/stg0a1b2c3d4e' }
        @{ Kind = 'aks-cluster'; Name = 'a virtual machine'; Path = 'Microsoft.Compute/virtualMachines/vm-forge-twin' }
        @{ Kind = 'aks-cluster'; Name = 'a node pool of a cluster'; Path = 'Microsoft.ContainerService/managedClusters/aks-0a1b2c3d4e/agentPools/np1' }
        @{ Kind = 'sql-server'; Name = 'a server of another provider that only ends like it'; Path = 'Microsoft.NotSql/servers/sql-0a1b2c3d4e' }
    ) {
        $id = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/$Path"
        $failure = Get-Failure { Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind $Kind -Id $id) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreWriteRefused'
        $failure.Exception.Reason | Should -BeExactly 'kind-mismatch'
        $failure.Exception.Message | Should -Not -Match ([regex]::Escape(($Path -split '/')[-1]))
        @(Get-DataRestoreCallLog -Mock $script:Mock).Count | Should -Be 0
        $script:Deleted.Count | Should -Be 0
        Should -Invoke -CommandName Invoke-CleanupDelete -ModuleName DataServiceRestore.Common -Times 0 -Exactly
    }

    It 'deletes a ref of the kind <Kind> whose id is of the type of its kind, through the one call, whatever the letter case of the type' -ForEach @(
        @{ Kind = 'sql-server'; Path = 'Microsoft.Sql/servers/sql-0a1b2c3d4e' }
        @{ Kind = 'sql-server'; Path = 'MICROSOFT.SQL/SERVERS/sql-0a1b2c3d4e' }
        @{ Kind = 'sql-database'; Path = 'Microsoft.Sql/servers/sql-0a1b2c3d4e/databases/appdb' }
        @{ Kind = 'postgres-server'; Path = 'Microsoft.DBforPostgreSQL/flexibleServers/psql-0a1b2c3d4e' }
        @{ Kind = 'mysql-server'; Path = 'Microsoft.DBforMySQL/flexibleServers/mysql-0a1b2c3d4e' }
        @{ Kind = 'cosmos-account'; Path = 'Microsoft.DocumentDB/databaseAccounts/cosmos-0a1b2c3d4e' }
        @{ Kind = 'aks-cluster'; Path = 'Microsoft.ContainerService/managedClusters/aks-0a1b2c3d4e' }
    ) {
        $id = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/$Path"
        $outcome = Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind $Kind -Id $id) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false
        $outcome.state | Should -BeExactly 'removed'
        $script:Deleted.Count | Should -Be 1
        $script:Deleted[0].ResourceId | Should -BeExactly $id
    }

    # A typed error names no value of the caller. The message of a not-proven resource is the likeliest to quote the id, the name or the tags that were read.
    It 'does not quote the id, the name, the group or a tag in the message of DataRestoreNotProven' {
        $named = Get-DataRestoreTestId -Group $script:TwinRg -Type 'Microsoft.Sql' -Name 'servers/sql-secret-name-55'
        Add-DataRestoreRoute -Mock $script:Mock -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Resources/tags/default$'; Body = (Get-DataRestoreTagsBody -Tag @{ drillId = 'dr-secret-run-66'; owner = 'secret-owner-77' }) })
        $failure = Get-Failure { Invoke-DataRestoreArmDelete -Ref (New-Ref -Kind 'sql-server' -Id $named) -ApiVersion $script:DeleteApi -Context $script:Context -Confirm:$false }
        $failure.FullyQualifiedErrorId | Should -Match 'DataRestoreNotProven'
        $failure.Exception.Message | Should -Not -Match 'sql-secret-name-55|dr-secret-run-66|secret-owner-77|rg-forge-vtwin|00000000-0000'
    }

    # What the stage-module framework does: Invoke-RestoreCleanupHandler runs `& $RemoveFunction -Ref $ref -Context $context` with no confirmation switch; the Remove functions of the
    # handlers (storage-account.ps1, role-assignment.ps1, private-endpoint.ps1, private-dns-zone.ps1) have no ShouldProcess and pass no switch to Invoke-CleanupDelete; the one
    # caller of Invoke-RestoreCleanup, Invoke-DrDrill, passes -Confirm:$false, so $ConfirmPreference is None below it. A handler of this group calls the wrapper the same way.
    It 'deletes without a prompt when it is called as a cleanup handler calls a Remove function: no confirmation switch, below a caller that turned confirmation off' {
        function Remove-ExampleDataResource {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A test double of a cleanup handler: like the real ones it has no ShouldProcess of its own and passes no switch, which is what the test is about.')]
            [CmdletBinding()]
            param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)
            Invoke-DataRestoreArmDelete -Ref $Ref -ApiVersion '2023-08-01' -Context $Context
        }
        $ref = New-Ref -Kind 'sql-server' -Id $script:Server
        $answer = & {
            param($RemoveFunction, $RefArgument, $ContextArgument)
            $ConfirmPreference = 'None'
            @(& $RemoveFunction -Ref $RefArgument -Context $ContextArgument)
        } ${function:Remove-ExampleDataResource} $ref $script:Context
        @($answer).Count | Should -Be 1
        $answer[0].state | Should -BeExactly 'removed'
        $script:Deleted.Count | Should -Be 1
    }

    It 'asks through ShouldProcess only: no ShouldContinue, no Read-Host, no host prompt, no credential request and no -Confirm of its own' {
        $ast = Get-FunctionAst -Name 'Invoke-DataRestoreArmDelete'
        $names = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        foreach ($forbidden in @('Read-Host', 'Get-Credential', 'Out-GridView', 'Write-Host')) { $names | Should -Not -Contain $forbidden }
        @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandParameterAst] -and [string]::Equals($n.ParameterName, 'Confirm', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count | Should -Be 0
        @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.MemberExpressionAst] -and $n.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Member.Value -cin @('ShouldContinue', 'PromptForChoice', 'Prompt', 'PromptForCredential') }, $true)).Count | Should -Be 0
        @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and [string]::Equals($n.VariablePath.UserPath, 'Host', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count | Should -Be 0
    }

    Context 'a wrapper that calls Invoke-CleanupDelete before its checks, written here as a mutant of the function' {

        BeforeAll {
            $script:MutantText = @'
function Invoke-DataRestoreArmDeleteMutant {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)]$Ref, [Parameter(Mandatory)][string]$ApiVersion, [Parameter(Mandatory)]$Context)
    $outcome = Invoke-CleanupDelete -ResourceId $Ref.resourceId -ApiVersion $ApiVersion -Context $Context
    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $Ref.resourceId
    if (-not $PSCmdlet.ShouldProcess($Ref.resourceId, 'delete')) { return }
    $proof = Test-DataRestoreRunProvenance -Ref $Ref -Context $Context
    if (-not $proof.exists) { return [pscustomobject]@{ state = 'skipped'; reason = 'not-found' } }
    if (-not $proof.proven) { throw 'not proven' }
    $outcome
}
'@
        }

        It 'reaches the mock for <Name>: the same row that the real wrapper stops before the call' -ForEach $script:Refusals {
            $module = Get-Module -Name DataServiceRestore.Common
            $ref = New-Ref -Kind 'sql-server' -Id $Id
            $failure = Get-Failure { & $module { param($Text, $Ref, $Api, $Context) . ([scriptblock]::Create($Text)); Invoke-DataRestoreArmDeleteMutant -Ref $Ref -ApiVersion $Api -Context $Context -Confirm:$false } $script:MutantText $ref $script:DeleteApi (New-Context) }
            $failure | Should -Not -BeNullOrEmpty
            $script:Deleted.Count | Should -Be 1 -Because 'the mutant calls the delete before it checks'
            $real = Get-Failure { Invoke-DataRestoreArmDelete -Ref $ref -ApiVersion $script:DeleteApi -Context (New-Context) -Confirm:$false }
            $real | Should -Not -BeNullOrEmpty
            $script:Deleted.Count | Should -Be 1 -Because 'the real wrapper added no call'
        }
    }

    It 'holds no DELETE call, no loop and no wait of its own: its one mutating command is Invoke-CleanupDelete' {
        $ast = Get-FunctionAst -Name 'Invoke-DataRestoreArmDelete'
        $commands = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        @($commands | Where-Object { $_ -ceq 'Invoke-CleanupDelete' }).Count | Should -Be 1
        $commands | Should -Not -Contain 'Start-Sleep'
        $commands | Should -Not -Contain 'Invoke-ScanAzRest'
        $commands | Should -Not -Contain 'Invoke-ScanAzGraph'
        $commands | Should -Not -Contain 'az'
        @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.LoopStatementAst] }, $true)).Count | Should -Be 0
        @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and [string]::Equals($n.Value, 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count | Should -Be 0
    }
}

Describe 'the rules of the whole module' {

    It 'parses, is ASCII, sets strict mode and stops on an error' {
        @($script:Errors).Count | Should -Be 0
        @([System.Text.Encoding]::UTF8.GetBytes($script:ModuleText) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        $script:ModuleText | Should -Match '(?m)^Set-StrictMode -Version Latest\s*$'
        $script:ModuleText | Should -Match "(?m)^\`$ErrorActionPreference = 'Stop'\s*$"
        $script:ModuleText | Should -Match '#Requires -Version 7\.4'
    }

    It 'imports the four modules whose functions it calls, at its top, by a path built from its own folder, and never with -Force' {
        foreach ($name in @('RestoreProvider.psm1', 'ForgeRunTag.psm1', 'ScanEngine.Common.psm1', 'ScanQuery.psm1')) {
            $script:ModuleText | Should -Match ("Import-Module\s+\(Join-Path\s+\`$PSScriptRoot\s+'" + [regex]::Escape($name) + "'\)") -Because "it imports $name"
        }
        $imports = @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Import-Module' }, $true))
        foreach ($import in $imports) {
            $names = @($import.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
            $names | Should -Not -Contain 'Force'
            $names | Should -Not -Contain 'Global'
        }
    }

    It 'has no Write-Host, no output cmdlet that could log a token or a body, and no empty catch' {
        $commands = @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $commands | Should -Not -Contain 'Write-Host'
        $commands | Should -Not -Contain 'Out-Host'
        $commands | Should -Not -Contain 'Write-Output'
        $commands | Should -Not -Contain 'Invoke-RestMethod'
        $commands | Should -Not -Contain 'Invoke-WebRequest'
        $commands | Should -Not -Contain 'az'
        $commands | Should -Not -Contain 'Invoke-Expression'
        @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] -and @($n.Body.Statements).Count -eq 0 }, $true)).Count | Should -Be 0
    }

    It 'has no DELETE call anywhere: no string DELETE, no az, no -Method that is not a constant GET or PUT, and no polling loop for a 202' {
        @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and [string]::Equals($n.Value, 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count | Should -Be 0
        $rest = @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-ScanAzRest' }, $true))
        foreach ($call in $rest) {
            $elements = @($call.CommandElements)
            $methodIndex = -1
            for ($index = 0; $index -lt $elements.Count; $index++) { if ($elements[$index] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$index].ParameterName -ceq 'Method') { $methodIndex = $index } }
            $splatted = @($elements | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted }).Count
            if ($methodIndex -ge 0) {
                $value = $elements[$methodIndex + 1]
                $value | Should -BeOfType [System.Management.Automation.Language.StringConstantExpressionAst]
                $value.Value | Should -BeIn @('GET', 'PUT')
            }
            else { $splatted | Should -Be 0 -Because 'a splatted Method could hide a DELETE' }
        }
        $names = @(Get-FunctionAst -Name 'Wait-DataRestoreResource')
        $names.Count | Should -Be 1
    }

    It 'calls Invoke-CleanupDelete in one place, inside Invoke-DataRestoreArmDelete, and Test-RunTagProvenance in one place, inside Test-DataRestoreRunProvenance' {
        foreach ($pair in @(@{ Command = 'Invoke-CleanupDelete'; Owner = 'Invoke-DataRestoreArmDelete' }, @{ Command = 'Test-RunTagProvenance'; Owner = 'Test-DataRestoreRunProvenance' })) {
            $calls = @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq $pair.Command }, $true))
            $calls.Count | Should -Be 1 -Because "$($pair.Command) has one call site"
            $parent = $calls[0].Parent
            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
            $parent.Name | Should -BeExactly $pair.Owner
        }
    }

    It 'builds no tag set, reads no tag and compares no run id: no tag key, no member named tags, no Tags API text, no comparison with drillId or createdByRunId' {
        $keys = @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true) | ForEach-Object { $_.KeyValuePairs } | ForEach-Object { $_.Item1.Extent.Text.Trim("'", '"') })
        foreach ($forbidden in @('drillId', 'forge-drill-id', 'forge-ttl-minutes', 'forge-expires-utc', 'forge-role', 'forge-lab')) { $keys | Should -Not -Contain $forbidden }
        @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.MemberExpressionAst] -and $n.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and [string]::Equals($n.Member.Value, 'tags', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count | Should -Be 0
        $script:ModuleText | Should -Not -Match 'Microsoft\.Resources/tags'
        $script:ModuleText | Should -Not -Match "tags/default"
        $comparisons = @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.BinaryExpressionAst] -or ($n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -ceq 'Equals') }, $true))
        foreach ($comparison in $comparisons) { $comparison.Extent.Text | Should -Not -Match 'drillId|createdByRunId' }
    }

    It 'takes its tags from Get-ForgeRunTag with the run id and the TTL of the context and never with -Now: <Name>' -ForEach @(
        @{ Name = 'New-DataRestorePrivateAccess' }, @{ Name = 'New-DataRestoreFlexibleNetwork' }
    ) {
        $ast = Get-FunctionAst -Name $Name
        $calls = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Get-ForgeRunTag' }, $true))
        $calls.Count | Should -BeGreaterThan 0
        foreach ($call in $calls) {
            $text = $call.Extent.Text
            $text | Should -Match '-RunId\s+\$Context\.RunId'
            $text | Should -Match '-TtlMinutes\s+\$Context\.Extension\.TtlMinutes'
            $text | Should -Not -Match '-Now'
        }
    }

    It 'sends a PUT only from the two functions that create the private access, and never a PATCH or a POST of its own' {
        $rest = @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-ScanAzRest' }, $true))
        foreach ($call in $rest) {
            $text = $call.Extent.Text
            $text | Should -Not -Match "-Method\s+'?(POST|PATCH|DELETE)"
            if ($text -match "-Method\s+'?PUT") {
                $parent = $call.Parent
                while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
                $parent.Name | Should -BeIn @('New-DataRestorePrivateAccess', 'New-DataRestoreFlexibleNetwork', 'Invoke-DataRestorePut')
            }
        }
    }

    It 'has no password, key, SAS or connection string parameter or variable, and reads no key: the words listKeys, listConnectionStrings and regenerateKey are not in it' {
        $script:ModuleText | Should -Not -Match '(?i)listKeys|listConnectionStrings|regenerateKey|readonlykeys|listCredentials|AdministratorLoginPassword|administratorLogin\b'
        $variables = @($script:ModuleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object { $_.VariablePath.UserPath } | Sort-Object -Unique)
        foreach ($name in $variables) { (Test-DataRestoreSecretName -Name $name) | Should -BeFalse -Because "the variable $name is named like a secret" }
    }

    It 'gives every function that writes help text or an error a message that carries no body, no url and no query' {
        $script:ModuleText | Should -Not -Match '(?i)Write-(Verbose|Debug|Information|Warning|Error)[^\r\n]*(\$Uri|\$Url|\$Body|\$response|\$answer)'
    }
}
