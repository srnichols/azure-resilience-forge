#Requires -Version 7.4
#Requires -Modules Pester

# StageOrchestrator.psm1, the stage orchestrator of the stage-module specification.
# This file covers the two functions that build the input of a run: New-StageContext, the only constructor of a stage context
#, and Resolve-TwinContext, which fills the Twin member. Everything is offline: Resolve-TwinContext is mocked where a context is
# built, the virtual-network list seam is mocked where the twin is resolved, and a fail-closed stand-in stops any call that reaches az.
# The shapes (the members of a context, the extension keys) are read from tests/stage-framework/fixtures/surface/stage-surface.json, which was
# committed before the code, so the module is held to the fixture and never the other way round.
# R54: one test file of 3,164 lines became StageOrchestrator.Tests.ps1 (the run of the modules), this file and StageOrchestratorPlan.Tests.ps1 (the plan
# script), as a pure move. The set-up that the three share is tests/stage-framework/mock-modules/lib/StageOrchestratorTestSetup.ps1; this file asks it for the part Context.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules' 'lib' 'StageOrchestratorTestSetup.ps1') -SetupPhase Discovery -SetupPart Context
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules' 'lib' 'StageOrchestratorTestSetup.ps1') -SetupPhase Run -SetupPart Context
}

AfterAll {
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules' 'lib' 'StageOrchestratorTestSetup.ps1') -SetupPhase Teardown -SetupPart Context
}

Describe 'New-StageContext: what it builds' {
    BeforeEach {
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ SubscriptionId = 'x'; ResourceGroup = 'x'; Region = 'x'; VnetId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/vnet-mock' } }
    }

    It 'holds exactly the members of the pinned stage context, in the pinned order, when only the eight mandatory parameters are given' {
        $arguments = Get-BaseArgument
        $context = New-StageContext @arguments
        ($context.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageContext.members) -join '|')
        $context.PSObject.Properties.Name | Should -Not -Contain 'TenantId'
    }

    It 'holds the empty document, the empty restore and the other defaults when only the eight mandatory parameters are given' {
        $arguments = Get-BaseArgument
        $context = New-StageContext @arguments
        $context.Manifest.PSObject.BaseObject | Should -BeOfType ([System.Management.Automation.PSCustomObject])
        @($context.Manifest.PSObject.Properties).Count | Should -Be 0
        ($context.Restore.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageContext.restoreMembers) -join '|')
        $context.Restore.Provider | Should -BeNullOrEmpty
        $context.Restore.RecoveryPoint | Should -BeNullOrEmpty
        @($context.Restore.Timings.PSObject.Properties).Count | Should -Be 0
        @($context.Restore.RestoredRefs).Count | Should -Be 0
        @($context.Restore.CleanupRefs).Count | Should -Be 0
        $context.WorkspaceResourceId | Should -BeExactly ''
        ($context.DrillWindow.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageContext.drillWindowMembers) -join '|')
        $context.DrillWindow.Start | Should -BeNullOrEmpty
        $context.DrillWindow.End | Should -BeNullOrEmpty
        $context.DeadlineUtc | Should -BeNullOrEmpty
        , $context.PriorResults | Should -BeOfType ([object[]])
        @($context.PriorResults).Count | Should -Be 0
        , $context.RestoredRefs | Should -BeOfType ([object[]])
        , $context.WorkloadShapes | Should -BeOfType ([string[]])
        @($context.WorkloadShapes).Count | Should -Be 0
    }

    It 'copies Stage, RunId, Region and the two group names unchanged and stores the subscription id in lower case' {
        # Letters, so that the case of the id shows: a GUID of digits only reads the same in both cases.
        $arguments = Get-BaseArgument
        $arguments['SubscriptionId'] = 'ABCDEF01-2345-6789-ABCD-EF0123456789'
        $context = New-StageContext @arguments
        $context.Stage | Should -BeExactly 'restore'
        $context.RunId | Should -BeExactly 'run-test-1'
        $context.Region | Should -BeExactly 'westeurope'
        $context.SourceCellRg | Should -BeExactly 'rg-cell-source'
        $context.TwinRg | Should -BeExactly 'rg-twin-validation'
        $context.CellType | Should -BeExactly 'validation-twin'
        $context.SubscriptionId | Should -BeExactly 'abcdef01-2345-6789-abcd-ef0123456789'
        $context.Twin.SubscriptionId | Should -BeExactly 'abcdef01-2345-6789-abcd-ef0123456789'
    }

    It 'stores a relative artifacts folder as a full path against the current location, and creates nothing' {
        $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName })
        Push-Location -LiteralPath $TestDrive
        try {
            $arguments = Get-BaseArgument
            $arguments['ArtifactsDir'] = Join-Path 'relative' 'out'
            $context = New-StageContext @arguments
        }
        finally { Pop-Location }
        $expected = [System.IO.Path]::GetFullPath((Join-Path $TestDrive (Join-Path 'relative' 'out')))
        $context.ArtifactsDir | Should -BeExactly $expected
        [System.IO.Path]::IsPathRooted($context.ArtifactsDir) | Should -BeTrue
        Test-Path -LiteralPath $expected | Should -BeFalse
        @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName }) | Should -Be $before
    }

    It 'keeps a full artifacts path as it is' {
        $arguments = Get-BaseArgument
        $context = New-StageContext @arguments
        $context.ArtifactsDir | Should -BeExactly (Join-Path $TestDrive 'artifacts')
    }

    It 'asks Resolve-TwinContext once, with the lower-case subscription, the twin group, the region and the stage 1 result' {
        $stage1 = [pscustomobject]@{ stage = 1; data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = 'x' } } }
        $arguments = Get-BaseArgument
        $arguments['SubscriptionId'] = 'ABCDEF01-2345-6789-ABCD-EF0123456789'
        $arguments['Stage1Result'] = $stage1
        $null = New-StageContext @arguments
        Should -Invoke Resolve-TwinContext -ModuleName StageOrchestrator -Exactly 1 -Scope It
        Should -Invoke Resolve-TwinContext -ModuleName StageOrchestrator -Exactly 1 -Scope It -ParameterFilter {
            $SubscriptionId -ceq 'abcdef01-2345-6789-abcd-ef0123456789' -and $ResourceGroup -ceq 'rg-twin-validation' -and $Region -ceq 'westeurope' -and [object]::ReferenceEquals($Stage1Result, $stage1)
        }
    }

    It 'takes Twin.VnetId from Resolve-TwinContext and the other three Twin members from its own parameters' {
        $arguments = Get-BaseArgument
        $context = New-StageContext @arguments
        ($context.Twin.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageContext.twinMembers) -join '|')
        $context.Twin.SubscriptionId | Should -BeExactly $script:SubscriptionId
        $context.Twin.ResourceGroup | Should -BeExactly 'rg-twin-validation'
        $context.Twin.Region | Should -BeExactly 'westeurope'
        $context.Twin.VnetId | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/vnet-mock'
    }

    It 'leaves Twin.VnetId null when Resolve-TwinContext gives no usable one: <Label>' -ForEach $script:TwinAnswerCase {
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith ({ $Answer }.GetNewClosure())
        $arguments = Get-BaseArgument
        $context = New-StageContext @arguments
        $context.Twin.VnetId | Should -BeNullOrEmpty
        ($context.Twin.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageContext.twinMembers) -join '|')
    }

    It 'does not copy a member that Resolve-TwinContext adds to the twin' {
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ SubscriptionId = 'other'; ResourceGroup = 'other'; Region = 'other'; VnetId = '/v'; AddressPrefixes = @('10.0.0.0/16') } }
        $arguments = Get-BaseArgument
        $context = New-StageContext @arguments
        ($context.Twin.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageContext.twinMembers) -join '|')
        $context.Twin.ResourceGroup | Should -BeExactly 'rg-twin-validation'
        $context.Twin.Region | Should -BeExactly 'westeurope'
    }

    It 'keeps what the optional parameters say' {
        $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ modules = [pscustomobject]@{} } }
        $start = [datetime]::new(2026, 11, 4, 10, 0, 0, [System.DateTimeKind]::Utc)
        $end = [datetime]::new(2026, 11, 4, 11, 30, 0, [System.DateTimeKind]::Utc)
        $deadline = [datetime]::new(2026, 11, 4, 12, 0, 0, [System.DateTimeKind]::Utc)
        $workspace = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-log/providers/Microsoft.OperationalInsights/workspaces/ws-1'
        $arguments = Get-BaseArgument
        $arguments['Manifest'] = $manifest
        $arguments['WorkspaceResourceId'] = $workspace
        $arguments['DrillStartUtc'] = $start
        $arguments['DrillEndUtc'] = $end
        $arguments['DeadlineUtc'] = $deadline
        $context = New-StageContext @arguments
        [object]::ReferenceEquals($context.Manifest, $manifest) | Should -BeTrue
        $context.WorkspaceResourceId | Should -BeExactly $workspace
        $context.DrillWindow.Start | Should -Be $start
        $context.DrillWindow.Start.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $context.DrillWindow.End | Should -Be $end
        $context.DeadlineUtc | Should -Be $deadline
        $context.DeadlineUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
    }

    It 'accepts a drill window of one instant, and a start or an end alone' {
        $instant = [datetime]::new(2026, 11, 4, 10, 0, 0, [System.DateTimeKind]::Utc)
        $arguments = Get-BaseArgument
        $arguments['DrillStartUtc'] = $instant
        $arguments['DrillEndUtc'] = $instant
        (New-StageContext @arguments).DrillWindow.End | Should -Be $instant
        $alone = Get-BaseArgument
        $alone['DrillEndUtc'] = $instant
        $withEnd = New-StageContext @alone
        $withEnd.DrillWindow.Start | Should -BeNullOrEmpty
        $withEnd.DrillWindow.End | Should -Be $instant
    }

    It 'accepts a manifest that is a hashtable' {
        $arguments = Get-BaseArgument
        $arguments['Manifest'] = @{ spec = @{ modules = @{} } }
        $context = New-StageContext @arguments
        $context.Manifest.PSObject.BaseObject | Should -BeOfType ([hashtable])
    }

    It 'keeps the restored refs, the distinct shapes of them in ordinal order, the cleanup refs and the other members of a restore' {
        $files = [pscustomobject]@{ kind = 'blob-container'; shape = 'files'; resourceId = '/subscriptions/x/storage/1' }
        $diskA = [pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = '/subscriptions/x/vm/1' }
        $database = @{ kind = 'sql-database'; shape = 'database'; resourceId = '/subscriptions/x/sql/1' }
        $filesAgain = [pscustomobject]@{ kind = 'file-share'; shape = 'files'; resourceId = '/subscriptions/x/share/1'; container = 'c1'; prefix = 'p/'; restorePointId = 'rp-1'; sourceVaultId = '/subscriptions/x/vault/1' }
        $cleanup = Get-ValidCleanupRef
        $restore = [pscustomobject]@{
            Provider      = 'azure-backup'
            RecoveryPoint = 'rp-2026-11-04'
            Timings       = [pscustomobject]@{ startedAt = '2026-11-04T10:00:00Z' }
            RestoredRefs  = @($files, $diskA, $database, $filesAgain)
            CleanupRefs   = @($cleanup)
        }
        $arguments = Get-BaseArgument
        $arguments['Restore'] = $restore
        $context = New-StageContext @arguments
        @($context.RestoredRefs).Count | Should -Be 4
        [object]::ReferenceEquals($context.RestoredRefs, $context.Restore.RestoredRefs) | Should -BeTrue
        [object]::ReferenceEquals(@($context.RestoredRefs)[0], $files) | Should -BeTrue
        , $context.WorkloadShapes | Should -BeOfType ([string[]])
        ($context.WorkloadShapes -join '|') | Should -BeExactly 'database|files|vm-disk'
        $context.Restore.Provider | Should -BeExactly 'azure-backup'
        $context.Restore.RecoveryPoint | Should -BeExactly 'rp-2026-11-04'
        $context.Restore.Timings.startedAt | Should -BeExactly '2026-11-04T10:00:00Z'
        @($context.Restore.CleanupRefs).Count | Should -Be 1
        $context.Restore.CleanupRefs[0].jobId | Should -BeExactly 'job-1'
        [object]::ReferenceEquals($context.Restore, $restore) | Should -BeFalse -Because 'the context holds its own Restore object, so a later change to it never reaches the caller'
    }

    It 'copies the lists of refs, so that a later change by the caller does not reach the context' {
        $first = Get-ValidRef
        $second = Get-ValidRef
        $callerRefs = [object[]]@($first)
        $callerCleanup = [object[]]@(Get-ValidCleanupRef)
        $arguments = Get-BaseArgument
        $arguments['Restore'] = [pscustomobject]@{ RestoredRefs = $callerRefs; CleanupRefs = $callerCleanup }
        $context = New-StageContext @arguments
        $callerRefs[0] = $second
        $callerCleanup[0] = $null
        [object]::ReferenceEquals($context.RestoredRefs[0], $first) | Should -BeTrue
        $context.Restore.CleanupRefs[0] | Should -Not -BeNullOrEmpty
    }

    It 'fills the members of a restore that the caller leaves out, and reads a restore that is a hashtable' {
        $arguments = Get-BaseArgument
        $arguments['Restore'] = @{ Provider = 'p1' }
        $context = New-StageContext @arguments
        $context.Restore.Provider | Should -BeExactly 'p1'
        $context.Restore.RecoveryPoint | Should -BeNullOrEmpty
        @($context.Restore.Timings.PSObject.Properties).Count | Should -Be 0
        @($context.Restore.RestoredRefs).Count | Should -Be 0
        @($context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'turns a null Timings, RestoredRefs or CleanupRefs of a restore into the empty one' {
        $arguments = Get-BaseArgument
        $arguments['Restore'] = [pscustomobject]@{ Provider = 'p1'; Timings = $null; RestoredRefs = $null; CleanupRefs = $null }
        $context = New-StageContext @arguments
        @($context.Restore.Timings.PSObject.Properties).Count | Should -Be 0
        @($context.Restore.RestoredRefs).Count | Should -Be 0
        @($context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'builds a new object with new members on every call' {
        $arguments = Get-BaseArgument
        $first = New-StageContext @arguments
        $second = New-StageContext @arguments
        [object]::ReferenceEquals($first, $second) | Should -BeFalse
        foreach ($name in @('Manifest', 'Restore', 'Extension', 'Twin', 'DrillWindow')) {
            [object]::ReferenceEquals($first.$name, $second.$name) | Should -BeFalse -Because "the member $name must not be shared between two contexts"
        }
        [object]::ReferenceEquals($first.PriorResults, $second.PriorResults) | Should -BeFalse
        $first.Restore.Provider = 'changed'
        $first.Extension.TtlMinutes = 31
        $second.Restore.Provider | Should -BeNullOrEmpty
        $second.Extension.TtlMinutes | Should -Be 480
    }

    It 'writes nothing and starts nothing' {
        $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName })
        $arguments = Get-BaseArgument
        $arguments['Restore'] = [pscustomobject]@{ RestoredRefs = @(Get-ValidRef); CleanupRefs = @(Get-ValidCleanupRef) }
        $null = New-StageContext @arguments
        @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName }) | Should -Be $before
        Should -Invoke Resolve-TwinContext -ModuleName StageOrchestrator -Exactly 1 -Scope It
    }
}

Describe 'New-StageContext: what it refuses' {
    BeforeEach {
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
    }

    It 'refuses <Label>, names -<Parameter> and builds nothing' -ForEach $script:RefusalCase {
        $arguments = Get-BaseArgument
        foreach ($key in $Edit.Keys) { if ($null -eq $Edit[$key]) { $arguments.Remove($key) } else { $arguments[$key] = $Edit[$key] } }
        $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName })
        $failure = Get-Failure { New-StageContext @arguments }
        $failure | Should -Not -BeNullOrEmpty -Because 'the input is invalid'
        $failure.Exception.Message | Should -Match $Parameter
        if ($Typed) {
            $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly $Parameter
        }
        Should -Invoke Resolve-TwinContext -ModuleName StageOrchestrator -Exactly 0 -Scope It
        @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName }) | Should -Be $before
    }

    It 'never repeats the value that it refuses: <Label>' -ForEach @(
        @{ Label = 'a subscription id'; Edit = @{ SubscriptionId = 'SECRET-SUBSCRIPTION-VALUE' }; Secret = 'SECRET-SUBSCRIPTION-VALUE' }
        @{ Label = 'a source group'; Edit = @{ SourceCellRg = 'SECRET/GROUP/VALUE' }; Secret = 'SECRET/GROUP/VALUE' }
        @{ Label = 'a twin group'; Edit = @{ TwinRg = 'SECRET/TWIN/VALUE' }; Secret = 'SECRET/TWIN/VALUE' }
        @{ Label = 'a workspace id'; Edit = @{ WorkspaceResourceId = 'SECRET-WORKSPACE-VALUE' }; Secret = 'SECRET-WORKSPACE-VALUE' }
        @{ Label = 'a manifest'; Edit = @{ Manifest = 'SECRET-MANIFEST-VALUE' }; Secret = 'SECRET-MANIFEST-VALUE' }
        @{ Label = 'a restore member'; Edit = @{ Restore = [pscustomobject]@{ 'SECRET-MEMBER' = 1 } }; Secret = 'SECRET-MEMBER' }
        @{ Label = 'a restored ref'; Edit = @{ Restore = [pscustomobject]@{ RestoredRefs = @('SECRET-REF-VALUE') } }; Secret = 'SECRET-REF-VALUE' }
        @{ Label = 'an extension key'; Edit = @{ Extension = @{ 'SECRET-KEY' = 1 } }; Secret = 'SECRET-KEY' }
        @{ Label = 'an extension value'; Edit = @{ Extension = @{ OssSubstrate = 'SECRET-SUBSTRATE-VALUE' } }; Secret = 'SECRET-SUBSTRATE-VALUE' }
    ) {
        $arguments = Get-BaseArgument
        foreach ($key in $Edit.Keys) { $arguments[$key] = $Edit[$key] }
        $failure = Get-Failure { New-StageContext @arguments }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception.Message | Should -Not -Match 'SECRET'
    }

    It 'refuses a missing <Name> without prompting, naming it (checked in a child process that cannot ask)' -ForEach @($script:MandatoryName | ForEach-Object { @{ Name = $_ } }) {
        # A missing mandatory parameter makes an interactive host ask for it. The child runs with -NonInteractive, so it can only fail.
        $arguments = Get-BaseArgument
        $arguments.Remove($Name)
        $table = ($arguments.Keys | ForEach-Object { "'$_' = '$($arguments[$_] -replace "'", "''")'" }) -join '; '
        $code = @(
            "`$ErrorActionPreference = 'Stop'"
            "Import-Module '$((Join-Path $script:LibRoot 'ScanJson.psm1'))'"
            "Import-Module '$((Join-Path $script:LibRoot 'ScanEngine.Common.psm1'))'"
            "Import-Module '$((Join-Path $script:LibRoot 'StageModule.Common.psm1'))'"
            "Import-Module '$script:ModulePath'"
            "`$arguments = @{ $table }"
            'try { $null = New-StageContext @arguments; Write-Output ''no error'' } catch { Write-Output $_.Exception.Message }'
        ) -join "`n"
        $encoded = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code))
        $output = @(& pwsh -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1 | ForEach-Object { "$_" }) -join "`n"
        $output | Should -Match $Name
        $output | Should -Not -Match 'no error'
    }

    It 'checks the stage and the cell type again, ordinally, because ValidateSet compares with the culture: <Label>' -ForEach $script:IgnorableCase {
        # The premise: on a runtime with ICU, ValidateSet lets a value with an ignorable character through and only the module's own check
        # refuses it, with the typed error. On a runtime without ICU ValidateSet refuses it first, with a binding error.
        $set = if ($Parameter -ceq 'Stage') { @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond') } else { @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics') }
        $letsThrough = $true
        $probe = [scriptblock]::Create("param([ValidateSet('$($set -join "','")', IgnoreCase = `$false)][string]`$Value) 'accepted'")
        try { $null = & $probe -Value $Value } catch { $letsThrough = $false }
        $arguments = Get-BaseArgument
        $arguments[$Parameter] = $Value
        $failure = Get-Failure { New-StageContext @arguments }
        $failure | Should -Not -BeNullOrEmpty
        if ($letsThrough) {
            $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid' -Because 'ValidateSet let the value through, so the module must refuse it'
            $failure.Exception.ParamName | Should -BeExactly $Parameter
        }
        Should -Invoke Resolve-TwinContext -ModuleName StageOrchestrator -Exactly 0 -Scope It
    }

    It 'reports the first problem in the order of the parameters when two are wrong' {
        $arguments = Get-BaseArgument
        $arguments['SubscriptionId'] = 'not-a-guid'
        $arguments['TwinRg'] = 'rg/twin'
        $arguments['CellType'] = 'forensic'
        $failure = Get-Failure { New-StageContext @arguments }
        $failure.Exception.ParamName | Should -BeExactly 'SubscriptionId'
    }

    It 'refuses a twin group that equals the source group with the safety guard, and names both parameters without repeating the name' {
        $arguments = Get-BaseArgument
        $arguments['TwinRg'] = 'RG-CELL-SOURCE'
        $failure = Get-Failure { New-StageContext @arguments }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
        $failure.Exception.Message | Should -Match 'TwinRg'
        $failure.Exception.Message | Should -Match 'SourceCellRg'
        $failure.Exception.Message | Should -Not -Match 'rg-cell-source'
        $failure.Exception.Message | Should -Not -Match 'SAFETY GUARD' -Because 'the message of the guard repeats both names'
    }

    It 'refuses a restore with an unknown member naming the member only when it is a plain identifier' {
        $plain = Get-BaseArgument
        $plain['Restore'] = [pscustomobject]@{ Extra = 1 }
        (Get-Failure { New-StageContext @plain }).Exception.Message | Should -Match 'Extra'
        $odd = Get-BaseArgument
        $odd['Restore'] = [pscustomobject]@{ 'not a plain name!' = 1 }
        (Get-Failure { New-StageContext @odd }).Exception.Message | Should -Not -Match 'not a plain name'
    }
}

Describe 'New-StageContext: the extension keys of the stage' {
    BeforeEach {
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
    }

    It 'has the 18 pinned rows in stage order, each stage with TtlMinutes first, and no other stage list' {
        @($script:Fixture.extensionKeys).Count | Should -Be 18
        foreach ($stage in @($script:Fixture.vocabularies.stages)) {
            $rows = Get-ExtensionRow -Stage $stage
            $rows.Count | Should -BeGreaterThan 0
            $rows[0].name | Should -BeExactly 'TtlMinutes'
        }
        (@($script:Fixture.extensionKeys | ForEach-Object { $_.stage } | Select-Object -Unique) -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stages) -join '|')
    }

    It 'gives stage <StageName> an Extension with one property per key of its list, in list order, holding the pinned defaults when no -Extension is passed' -ForEach $script:StageCase {
        $arguments = Get-BaseArgument
        $arguments['Stage'] = $StageName
        $context = New-StageContext @arguments
        $rows = Get-ExtensionRow -Stage $StageName
        ($context.Extension.PSObject.Properties.Name -join '|') | Should -BeExactly (@($rows | ForEach-Object { $_.name }) -join '|')
        foreach ($row in $rows) {
            $value = $context.Extension.($row.name)
            if ($row.type -ceq 'string[]') {
                , $value | Should -BeOfType ([string[]])
                @($value).Count | Should -Be 0
            }
            elseif ($null -eq $row.default) { $value | Should -BeNullOrEmpty }
            else { $value | Should -BeExactly $row.default }
        }
    }

    It 'gives the same Extension when -Extension is an empty hashtable or null as when it is omitted' {
        $arguments = Get-BaseArgument
        $omitted = New-StageContext @arguments
        $arguments['Extension'] = @{}
        $empty = New-StageContext @arguments
        $arguments['Extension'] = $null
        $null = New-StageContext @arguments
        ($empty.Extension | ConvertTo-Json -Compress) | Should -BeExactly ($omitted.Extension | ConvertTo-Json -Compress)
    }

    It 'accepts the key <KeyName> of stage <KeyStage> with a value inside its range, and keeps the value' -ForEach $script:ExtensionKeyCase {
        $row = @(Get-ExtensionRow -Stage $KeyStage | Where-Object { $_.name -ceq $KeyName })[0]
        $value = Get-ValidExtensionValue -Row $row
        $arguments = Get-BaseArgument
        $arguments['Stage'] = $KeyStage
        $arguments['Extension'] = @{ $KeyName = $value }
        $context = New-StageContext @arguments
        $stored = $context.Extension.$KeyName
        if ($KeyType -ceq 'string[]') { (@($stored) -join '|') | Should -BeExactly (@($value) -join '|') }
        elseif ($KeyType -ceq 'any') { [object]::ReferenceEquals($stored, $value) | Should -BeTrue -Because 'a value of an any key is stored unchanged' }
        else { $stored | Should -BeExactly $value }
    }

    It 'refuses the key <KeyName> of stage <KeyStage> with a value of the wrong type, naming the key and the stage' -ForEach @($script:ExtensionKeyCase | Where-Object { $_.KeyType -cne 'any' }) {
        foreach ($wrong in @($script:WrongExtensionValue[$KeyType])) {
            $arguments = Get-BaseArgument
            $arguments['Stage'] = $KeyStage
            $arguments['Extension'] = @{ $KeyName = $wrong }
            $failure = Get-Failure { New-StageContext @arguments }
            $failure | Should -Not -BeNullOrEmpty -Because "a value of the wrong type for $KeyName"
            $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
            $failure.Exception.ParamName | Should -BeExactly 'Extension'
            $failure.Exception.Message | Should -Match $KeyName
            $failure.Exception.Message | Should -Match $KeyStage
        }
        Should -Invoke Resolve-TwinContext -ModuleName StageOrchestrator -Exactly 0 -Scope It
    }

    It 'refuses the numbers just outside the range of <KeyName> and accepts the two edges' -ForEach @($script:ExtensionKeyCase | Where-Object { $_.KeyType -ceq 'int' }) {
        $row = @(Get-ExtensionRow -Stage $KeyStage | Where-Object { $_.name -ceq $KeyName })[0]
        foreach ($edge in @([int]$row.range.min, [int]$row.range.max)) {
            $arguments = Get-BaseArgument
            $arguments['Stage'] = $KeyStage
            $arguments['Extension'] = @{ $KeyName = $edge }
            (New-StageContext @arguments).Extension.$KeyName | Should -Be $edge
        }
        foreach ($outside in @(([int]$row.range.min - 1), ([int]$row.range.max + 1), 0, -1, [int]::MaxValue, [int]::MinValue)) {
            $arguments = Get-BaseArgument
            $arguments['Stage'] = $KeyStage
            $arguments['Extension'] = @{ $KeyName = $outside }
            $failure = Get-Failure { New-StageContext @arguments }
            $failure | Should -Not -BeNullOrEmpty -Because "$outside is outside the range"
            $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
            $failure.Exception.Message | Should -Match $KeyName
        }
    }

    It 'refuses an OssSubstrate that is not aks or fixture, in any other letter case included' -ForEach @(
        @{ Substrate = 'local-container' }, @{ Substrate = 'FIXTURE' }, @{ Substrate = 'Aks' }, @{ Substrate = '' }, @{ Substrate = 'aks ' }, @{ Substrate = ('fixture' + [char]0x200B) }
    ) {
        $arguments = Get-BaseArgument
        $arguments['Extension'] = @{ OssSubstrate = $Substrate }
        $failure = Get-Failure { New-StageContext @arguments }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
        $failure.Exception.Message | Should -Match 'OssSubstrate'
    }

    It 'accepts a string of the longest allowed length for <KeyName> and refuses one character more' -ForEach @(
        @{ KeyName = 'OssFixtureDir'; Length = 260 }, @{ KeyName = 'OssTestRepositoryGroup'; Length = 90 }
    ) {
        $arguments = Get-BaseArgument
        $arguments['Extension'] = @{ $KeyName = ('a' * $Length) }
        (New-StageContext @arguments).Extension.$KeyName.Length | Should -Be $Length
        $arguments['Extension'] = @{ $KeyName = ('a' * ($Length + 1)) }
        $failure = Get-Failure { New-StageContext @arguments }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
        $failure.Exception.Message | Should -Match $KeyName
    }

    It 'accepts 64 address prefixes for the functional stage and refuses 65' {
        $prefixes = @(1..64 | ForEach-Object { "10.0.$_.0/24" })
        $arguments = Get-BaseArgument
        $arguments['Stage'] = 'functional'
        $arguments['Extension'] = @{ AddressPrefixes = [string[]]$prefixes }
        @((New-StageContext @arguments).Extension.AddressPrefixes).Count | Should -Be 64
        $arguments['Extension'] = @{ AddressPrefixes = [string[]]($prefixes + '10.1.0.0/24') }
        $failure = Get-Failure { New-StageContext @arguments }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
        $failure.Exception.Message | Should -Match 'AddressPrefixes'
    }

    It 'checks each address prefix: <Prefix>' -ForEach @(
        @{ Prefix = '10.0.0.0/16'; Valid = $true }
        @{ Prefix = 'fd00::/8'; Valid = $true }
        @{ Prefix = '2001:DB8::/32'; Valid = $true }
        @{ Prefix = '10.0.0.0'; Valid = $false }
        @{ Prefix = '10.0.0.0/'; Valid = $false }
        @{ Prefix = '/16'; Valid = $false }
        @{ Prefix = '10.0.0.0/1234'; Valid = $false }
        @{ Prefix = 'vnet/16'; Valid = $false }
        @{ Prefix = "10.0.0.0/16`n"; Valid = $false }
        @{ Prefix = ' 10.0.0.0/16'; Valid = $false }
        @{ Prefix = ''; Valid = $false }
    ) {
        $arguments = Get-BaseArgument
        $arguments['Stage'] = 'functional'
        $arguments['Extension'] = @{ AddressPrefixes = [string[]]@($Prefix) }
        $failure = Get-Failure { New-StageContext @arguments }
        if ($Valid) { $failure | Should -BeNullOrEmpty }
        else {
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
        }
    }

    It 'refuses a key of another stage: <KeyName> given to stage <WrongStage>' -ForEach @(
        @{ KeyName = 'OssSubstrate'; WrongStage = 'functional'; Value = 'aks' }
        @{ KeyName = 'OssFixtureDir'; WrongStage = 'scan'; Value = '' }
        @{ KeyName = 'OssTestRepositoryGroup'; WrongStage = 'protect'; Value = '' }
        @{ KeyName = 'AddressPrefixes'; WrongStage = 'restore'; Value = [string[]]@('10.0.0.0/16') }
        @{ KeyName = 'StageResults'; WrongStage = 'restore'; Value = 1 }
        @{ KeyName = 'Targets'; WrongStage = 'functional'; Value = 1 }
    ) {
        $arguments = Get-BaseArgument
        $arguments['Stage'] = $WrongStage
        $arguments['Extension'] = @{ $KeyName = $Value }
        $failure = Get-Failure { New-StageContext @arguments }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
        $failure.Exception.Message | Should -Match $KeyName
        $failure.Exception.Message | Should -Match $WrongStage
        Should -Invoke Resolve-TwinContext -ModuleName StageOrchestrator -Exactly 0 -Scope It
    }

    It 'refuses a key that no stage lists, and a key in another letter case: <KeyName>' -ForEach @(
        @{ KeyName = 'Nope' }, @{ KeyName = 'ttlMinutes' }, @{ KeyName = 'TTLMINUTES' }, @{ KeyName = 'TtlMinutes ' }, @{ KeyName = 'ossSubstrate' }
    ) {
        $arguments = Get-BaseArgument
        $arguments['Extension'] = @{ $KeyName = 60 }
        $failure = Get-Failure { New-StageContext @arguments }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
        $failure.Exception.Message | Should -Match 'restore'
    }

    It 'refuses a key that is not a string and an extension that is not a hashtable' {
        $arguments = Get-BaseArgument
        $arguments['Extension'] = @{ 5 = 60 }
        $failure = Get-Failure { New-StageContext @arguments }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
        $arguments['Extension'] = [pscustomobject]@{ TtlMinutes = 60 }
        (Get-Failure { New-StageContext @arguments }) | Should -Not -BeNullOrEmpty
        $arguments['Extension'] = 'TtlMinutes'
        (Get-Failure { New-StageContext @arguments }) | Should -Not -BeNullOrEmpty
        Should -Invoke Resolve-TwinContext -ModuleName StageOrchestrator -Exactly 0 -Scope It
    }

    It 'refuses the whole extension when one key is wrong, and builds nothing' {
        $arguments = Get-BaseArgument
        $arguments['Extension'] = @{ TtlMinutes = 60; OssSubstrate = 'bad' }
        (Get-Failure { New-StageContext @arguments }) | Should -Not -BeNullOrEmpty
        Should -Invoke Resolve-TwinContext -ModuleName StageOrchestrator -Exactly 0 -Scope It
    }

    It 'stores an int key as an int, and does not change the hashtable that it was given' {
        $extension = @{ TtlMinutes = 60; OssSubstrate = 'fixture' }
        $arguments = Get-BaseArgument
        $arguments['Extension'] = $extension
        $context = New-StageContext @arguments
        $context.Extension.TtlMinutes | Should -BeOfType ([int])
        $context.Extension.OssSubstrate | Should -BeExactly 'fixture'
        $context.Extension.OssFixtureDir | Should -BeExactly ''
        $extension.Count | Should -Be 2
        [object]::ReferenceEquals($context.Extension, $extension) | Should -BeFalse
    }

    It 'gives new default objects on every call for an array key' {
        $arguments = Get-BaseArgument
        $arguments['Stage'] = 'functional'
        $first = New-StageContext @arguments
        $second = New-StageContext @arguments
        [object]::ReferenceEquals($first.Extension.AddressPrefixes, $second.Extension.AddressPrefixes) | Should -BeFalse
    }

    It 'copies an address prefix list, so a later change by the caller does not reach the context' {
        $list = [string[]]@('10.0.0.0/16')
        $arguments = Get-BaseArgument
        $arguments['Stage'] = 'functional'
        $arguments['Extension'] = @{ AddressPrefixes = $list }
        $context = New-StageContext @arguments
        $list[0] = '192.168.0.0/16'
        $context.Extension.AddressPrefixes[0] | Should -BeExactly '10.0.0.0/16'
    }
}

Describe 'Resolve-TwinContext' {
    BeforeAll {
        $script:Sub = '00000000-0000-0000-0000-000000000000'
        $script:Group = 'rg-twin-validation'
        function New-Network {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Id)
            [pscustomobject]@{ id = $Id; name = 'n'; type = 'Microsoft.Network/virtualNetworks' }
        }
        function Get-NetworkId {
            param([string]$Subscription = $script:Sub, [string]$Group = $script:Group, [string]$Name = 'vnet-twin')
            "/subscriptions/$Subscription/resourceGroups/$Group/providers/Microsoft.Network/virtualNetworks/$Name"
        }
    }

    BeforeEach {
        $state = @{ Response = [pscustomobject]@{ value = @((New-Network -Id (Get-NetworkId))) }; Throw = $false }
        Mock Get-TwinVnetList -ModuleName StageOrchestrator -MockWith ({
                if ($state.Throw) { throw 'the list could not be read' }
                $state.Response
            }.GetNewClosure())
    }

    It 'returns the Twin members and nothing else' {
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope'
        ($twin.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageContext.twinMembers) -join '|')
        $twin.SubscriptionId | Should -BeExactly $script:Sub
        $twin.ResourceGroup | Should -BeExactly $script:Group
        $twin.Region | Should -BeExactly 'westeurope'
    }

    It 'gives the id of the one network of the twin group, as the service wrote it, with one list call for that group' {
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope'
        $twin.VnetId | Should -BeExactly (Get-NetworkId)
        Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 1 -Scope It
        Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 1 -Scope It -ParameterFilter { $SubscriptionId -ceq $script:Sub -and $ResourceGroup -ceq $script:Group }
    }

    It 'gives the id of the one network in another letter case of the group, because Azure compares group names without case' {
        $written = Get-NetworkId -Subscription ($script:Sub.ToUpperInvariant()) -Group 'RG-TWIN-VALIDATION' -Name 'VNET-Twin'
        $state.Response = [pscustomobject]@{ value = @((New-Network -Id $written)) }
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope'
        $twin.VnetId | Should -BeExactly $written
    }

    It 'leaves VnetId null when the list gives <Label>' -ForEach $script:VnetListCase {
        $state.Response = $Response
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope'
        $twin.VnetId | Should -BeNullOrEmpty
        $twin.SubscriptionId | Should -BeExactly $script:Sub
        $twin.ResourceGroup | Should -BeExactly $script:Group
    }

    It 'leaves VnetId null and does not throw when the read fails' {
        $state.Throw = $true
        { $null = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope' } | Should -Not -Throw
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope'
        $twin.VnetId | Should -BeNullOrEmpty
        $twin.Region | Should -BeExactly 'westeurope'
    }

    It 'uses the vnetId of stage 1 when it is in the twin group, with no list call' {
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = (Get-NetworkId -Name 'vnet-from-stage-1') } } }
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope' -Stage1Result $stage1
        $twin.VnetId | Should -BeExactly (Get-NetworkId -Name 'vnet-from-stage-1')
        Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 0 -Scope It
    }

    It 'uses the vnetId of stage 1 when it names the twin group in another letter case, as Stage 1 wrote it' {
        $written = Get-NetworkId -Subscription ($script:Sub.ToUpperInvariant()) -Group 'RG-Twin-Validation' -Name 'vnet-from-stage-1'
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $written } } }
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope' -Stage1Result $stage1
        $twin.VnetId | Should -BeExactly $written
        Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 0 -Scope It
    }

    It 'ignores a vnetId of stage 1 that is outside the twin group (<Label>) and falls back to the single network of the group' -ForEach @(
        @{ Label = 'another group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/x' }
        @{ Label = 'another group in capitals'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/RG-OTHER/providers/Microsoft.Network/virtualNetworks/x' }
        @{ Label = 'another subscription'; Id = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/x' }
        @{ Label = 'a group whose name starts with the twin group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation-2/providers/Microsoft.Network/virtualNetworks/x' }
        @{ Label = 'a group whose name ends with the twin group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/xrg-twin-validation/providers/Microsoft.Network/virtualNetworks/x' }
        @{ Label = 'a subnet of a network of the twin group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/x/subnets/s' }
        @{ Label = 'another resource type'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Storage/storageAccounts/x' }
        @{ Label = 'text that is no id'; Id = 'vnet-twin' }
        @{ Label = 'an empty text'; Id = '' }
        @{ Label = 'an id with a query string'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/x?a=b' }
        @{ Label = 'an id that ends with a line feed'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/x`n" }
        @{ Label = 'a number'; Id = 5 }
    ) {
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $Id } } }
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope' -Stage1Result $stage1
        $twin.VnetId | Should -BeExactly (Get-NetworkId)
        Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 1 -Scope It
    }

    It 'leaves VnetId null when stage 1 names a network outside the group and the group has none' {
        $state.Response = [pscustomobject]@{ value = @() }
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = (Get-NetworkId -Group 'rg-other') } } }
        (Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope' -Stage1Result $stage1).VnetId | Should -BeNullOrEmpty
    }

    It 'reads a stage 1 result that has no usable twin as no vnetId: <Label>' -ForEach @(
        @{ Label = 'no data'; Stage1 = [pscustomobject]@{ stage = 1 } }
        @{ Label = 'data that is a string'; Stage1 = [pscustomobject]@{ data = 'x' } }
        @{ Label = 'data without twin'; Stage1 = [pscustomobject]@{ data = [pscustomobject]@{ other = 1 } } }
        @{ Label = 'a twin that is a string'; Stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = 'x' } } }
        @{ Label = 'a twin without vnetId'; Stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ resourceGroup = 'x' } } } }
        @{ Label = 'a hashtable without twin'; Stage1 = @{ data = @{} } }
    ) {
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope' -Stage1Result $Stage1
        $twin.VnetId | Should -BeExactly (Get-NetworkId)
        Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 1 -Scope It
    }

    It 'reads a stage 1 result that is a hashtable' {
        $stage1 = @{ data = @{ twin = @{ vnetId = (Get-NetworkId -Name 'from-hashtable') } } }
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope' -Stage1Result $stage1
        $twin.VnetId | Should -BeExactly (Get-NetworkId -Name 'from-hashtable')
        Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 0 -Scope It
    }

    It 'takes SubscriptionId, ResourceGroup and Region from its parameters and never from data.twin' {
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-000000000002'; resourceGroup = 'rg-other'; region = 'northeurope'; vnetId = (Get-NetworkId) } } }
        $twin = Resolve-TwinContext -SubscriptionId $script:Sub -ResourceGroup $script:Group -Region 'westeurope' -Stage1Result $stage1
        $twin.SubscriptionId | Should -BeExactly $script:Sub
        $twin.ResourceGroup | Should -BeExactly $script:Group
        $twin.Region | Should -BeExactly 'westeurope'
    }

    It 'refuses a subscription id or a group that is not valid, before it reads anything: <Label>' -ForEach @(
        @{ Label = 'a subscription id that is no GUID'; Arguments = @{ SubscriptionId = 'nope'; ResourceGroup = 'rg-twin-validation'; Region = 'westeurope' }; Parameter = 'SubscriptionId' }
        @{ Label = 'a group with a slash'; Arguments = @{ SubscriptionId = '00000000-0000-0000-0000-000000000000'; ResourceGroup = 'rg/twin'; Region = 'westeurope' }; Parameter = 'ResourceGroup' }
        @{ Label = 'a group with a query character'; Arguments = @{ SubscriptionId = '00000000-0000-0000-0000-000000000000'; ResourceGroup = 'rg?x=1'; Region = 'westeurope' }; Parameter = 'ResourceGroup' }
        @{ Label = 'a group that ends with a period'; Arguments = @{ SubscriptionId = '00000000-0000-0000-0000-000000000000'; ResourceGroup = 'rg-twin.'; Region = 'westeurope' }; Parameter = 'ResourceGroup' }
    ) {
        $failure = Get-Failure { Resolve-TwinContext @Arguments }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageContextInvalid'
        $failure.Exception.ParamName | Should -BeExactly $Parameter
        Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 0 -Scope It
    }
}

Describe 'Resolve-TwinContext through the one Azure door' {
    BeforeEach {
        $state = @{ Calls = [System.Collections.Generic.List[object]]::new(); ExitCode = 0; Output = @('{"value":[{"id":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/vnet-twin"}]}') }
        Mock az -ModuleName ScanEngine.Common -MockWith ({
                $state.Calls.Add(@($args | ForEach-Object { "$_" }))
                $global:LASTEXITCODE = $state.ExitCode
                $state.Output
            }.GetNewClosure())
    }

    It 'reads the virtual networks of the twin group with one GET through Invoke-ScanAzRest and nothing else' {
        $twin = Resolve-TwinContext -SubscriptionId '00000000-0000-0000-0000-000000000000' -ResourceGroup 'rg-twin-validation' -Region 'westeurope'
        $twin.VnetId | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/vnet-twin'
        Should -Invoke az -ModuleName ScanEngine.Common -Exactly 1 -Scope It
        ($state.Calls[0] -join ' ') | Should -Match '^rest --method get --url /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft\.Network/virtualNetworks\?api-version=20[0-9]{2}-[0-9]{2}-[0-9]{2} --only-show-errors -o json$'
    }

    It 'sends no body, no header and no other verb' {
        $null = Resolve-TwinContext -SubscriptionId '00000000-0000-0000-0000-000000000000' -ResourceGroup 'rg-twin-validation' -Region 'westeurope'
        $arguments = $state.Calls[0]
        $arguments | Should -Not -Contain '--body'
        $arguments | Should -Not -Contain '--headers'
        $arguments[2] | Should -BeExactly 'get'
    }

    It 'leaves VnetId null when az fails' {
        $state.ExitCode = 1
        $state.Output = @('ERROR: 403 Forbidden')
        $twin = Resolve-TwinContext -SubscriptionId '00000000-0000-0000-0000-000000000000' -ResourceGroup 'rg-twin-validation' -Region 'westeurope'
        $twin.VnetId | Should -BeNullOrEmpty
        Should -Invoke az -ModuleName ScanEngine.Common -Exactly 1 -Scope It
    }

    It 'leaves VnetId null when az answers with text that is not JSON' {
        $state.Output = @('not json')
        (Resolve-TwinContext -SubscriptionId '00000000-0000-0000-0000-000000000000' -ResourceGroup 'rg-twin-validation' -Region 'westeurope').VnetId | Should -BeNullOrEmpty
    }

    It 'leaves VnetId null when az answers with nothing' {
        $state.Output = @()
        (Resolve-TwinContext -SubscriptionId '00000000-0000-0000-0000-000000000000' -ResourceGroup 'rg-twin-validation' -Region 'westeurope').VnetId | Should -BeNullOrEmpty
    }

    It 'leaves VnetId null for a group that the one Azure door cannot carry, and calls nothing: a name with parentheses' {
        $twin = Resolve-TwinContext -SubscriptionId '00000000-0000-0000-0000-000000000000' -ResourceGroup 'rg-twin(1)' -Region 'westeurope'
        $twin.VnetId | Should -BeNullOrEmpty
        $twin.ResourceGroup | Should -BeExactly 'rg-twin(1)'
        Should -Invoke az -ModuleName ScanEngine.Common -Exactly 0 -Scope It
    }

    It 'does not call az when stage 1 names a network of the twin group' {
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/from-stage-1' } } }
        $twin = Resolve-TwinContext -SubscriptionId '00000000-0000-0000-0000-000000000000' -ResourceGroup 'rg-twin-validation' -Region 'westeurope' -Stage1Result $stage1
        $twin.VnetId | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-twin-validation/providers/Microsoft.Network/virtualNetworks/from-stage-1'
        Should -Invoke az -ModuleName ScanEngine.Common -Exactly 0 -Scope It
    }
}

Describe 'a stage context is built by New-StageContext and by nothing else' {
    BeforeAll {
        $script:DrPipelineRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline'
    }

    It 'finds no script or module under src/scripts/dr-pipeline that builds a context by hand, and finds the one literal of New-StageContext' {
        $hits = @(Find-HandBuiltStageContext -Path $script:DrPipelineRoot -AllowedFile $script:ModulePath)
        @($hits | Where-Object { -not $_.Allowed }) | Should -HaveCount 0
        $allowed = @($hits | Where-Object { $_.Allowed })
        $allowed | Should -HaveCount 1 -Because 'the scan must see the one constructor, or it is blind'
        $allowed[0].Function | Should -BeExactly 'New-StageContext'
    }

    It 'finds the literal of New-StageContext when nothing is allowed, so the allowance is the only thing that hides it' {
        $hits = @(Find-HandBuiltStageContext -Path $script:ModulePath)
        $hits | Should -HaveCount 1
        $hits[0].Allowed | Should -BeFalse
    }

    It 'finds a planted context built by hand: <Label>' -ForEach @(
        @{ Label = 'an object literal'; Text = '$context = [pscustomobject]@{ Twin = 1; Restore = 2 }' }
        @{ Label = 'an ordered literal with more members'; Text = '$context = [pscustomobject][ordered]@{ RunId = 1; Twin = 1; Restore = 2; Stage = 3 }' }
        @{ Label = 'a plain hashtable'; Text = '$context = @{ Twin = 1; Restore = 2 }' }
        @{ Label = 'quoted keys'; Text = '$context = @{ ''Twin'' = 1; "Restore" = 2 }' }
        @{ Label = 'keys in other letter cases'; Text = '$context = @{ twin = 1; RESTORE = 2 }' }
        @{ Label = 'a property table of New-Object'; Text = '$context = New-Object psobject -Property @{ Twin = 1; Restore = 2 }' }
        @{ Label = 'a literal inside a nested block of a function'; Text = 'function Get-Thing { if ($true) { return [pscustomobject]@{ Twin = 1; Restore = 2 } } }' }
    ) {
        $file = Join-Path $TestDrive 'planted-by-hand.ps1'
        [System.IO.File]::WriteAllText($file, $Text, [System.Text.UTF8Encoding]::new($false))
        $hits = @(Find-HandBuiltStageContext -Path $file)
        $hits | Should -HaveCount 1
        $hits[0].Allowed | Should -BeFalse
        $hits[0].Line | Should -Be 1
    }

    It 'does not flag an object with only a Twin or only a Restore member, nor a string or a comment that names both' -ForEach @(
        @{ Text = '$a = [pscustomobject]@{ Twin = 1; Other = 2 }' }
        @{ Text = '$a = [pscustomobject]@{ Restore = 1; Other = 2 }' }
        @{ Text = '$a = ''@{ Twin = 1; Restore = 2 }''' }
        @{ Text = '# @{ Twin = 1; Restore = 2 }' }
        @{ Text = '$a = @{ Twins = 1; Restores = 2 }' }
        @{ Text = '$a = @{ Twin = @{ X = 1 } }; $b = @{ Restore = 1 }' }
    ) {
        $file = Join-Path $TestDrive 'planted-clean.ps1'
        [System.IO.File]::WriteAllText($file, $Text, [System.Text.UTF8Encoding]::new($false))
        @(Find-HandBuiltStageContext -Path $file) | Should -HaveCount 0
    }

    It 'allows the literal only in the function New-StageContext of the allowed file' {
        $allowedFile = Join-Path $TestDrive 'StageOrchestrator.psm1'
        $literal = '[pscustomobject]@{ Twin = 1; Restore = 2 }'
        [System.IO.File]::WriteAllText($allowedFile, "function New-StageContext { $literal }`nfunction Other { $literal }", [System.Text.UTF8Encoding]::new($false))
        $hits = @(Find-HandBuiltStageContext -Path $allowedFile -AllowedFile $allowedFile)
        $hits | Should -HaveCount 2
        @($hits | Where-Object Allowed).Function | Should -BeExactly 'New-StageContext'
        @($hits | Where-Object { -not $_.Allowed }).Function | Should -BeExactly 'Other'
        $otherFile = Join-Path $TestDrive 'Elsewhere.psm1'
        [System.IO.File]::WriteAllText($otherFile, "function New-StageContext { $literal }", [System.Text.UTF8Encoding]::new($false))
        @(Find-HandBuiltStageContext -Path $otherFile -AllowedFile $allowedFile | Where-Object { -not $_.Allowed }) | Should -HaveCount 1
    }

    It 'searches a folder recursively and refuses a file that does not parse' {
        $folder = Join-Path $TestDrive 'scan-folder'
        $null = New-Item -ItemType Directory -Path (Join-Path $folder 'deep') -Force
        [System.IO.File]::WriteAllText((Join-Path $folder 'deep' 'hit.ps1'), '$x = @{ Twin = 1; Restore = 2 }', [System.Text.UTF8Encoding]::new($false))
        @(Find-HandBuiltStageContext -Path $folder) | Should -HaveCount 1
        [System.IO.File]::WriteAllText((Join-Path $folder 'broken.ps1'), 'function {', [System.Text.UTF8Encoding]::new($false))
        { Find-HandBuiltStageContext -Path $folder } | Should -Throw
        { Find-HandBuiltStageContext -Path (Join-Path $TestDrive 'missing') } | Should -Throw
    }
}
