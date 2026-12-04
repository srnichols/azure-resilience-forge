#Requires -Version 7.4
#Requires -Modules Pester

# What a result of the four restore providers holds alike, a part file of ProviderCoherence.Tests.ps1. The results are those of the scenarios
# of the generic provider suite of each provider (the committed templates, expanded the way the harnesses expand them), run through the real Invoke-RestoreProvider over the fake ARM of
# the stage-module framework: every restoredRefs entry of a completed restore validates against restored-ref.schema.json and carries restorePointId (the id of the point of the result) and sourceVaultId, which starts the id
# of the point; a completed restore reports the tier and the native word of the point that it read; a pre-flight that is unavailable ends with no recovery point and no timing
# and the findings that the providers and the libraries declare have the severity and the category of their table, read from the line that declares each (a table is
# one constant block per module). unverified: everything about the service; the fake models it. The finding of a Blob backup in the operational store (blob-operational-range, which the executor
# drops with an unavailable pre-flight) is asserted by AzureBackupBlob.Tests.ps1 and AzureBackupBlob.Wiring.Tests.ps1.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The sleep counter of the mock runs in the scope of the module that holds the mock, where only a global variable reaches the state of the test.')]
param()

BeforeDiscovery {
    $script:ProviderRow = @(
        @{ Provider = 'azure-backup-blob' }
        @{ Provider = 'azure-backup-disk' }
        @{ Provider = 'azure-backup-files' }
        @{ Provider = 'azure-backup-vm' }
    )
    # The findings of the table that the scripts declare as a line, with the file that declares each.
    $script:FindingRow = @(
        @{ File = 'stage-modules/restore/azure-backup-vm.ps1'; Id = 'completed-with-warnings'; Severity = 'medium'; Category = 'recovery' }
        @{ File = 'stage-modules/restore/azure-backup-vm.ps1'; Id = 'trigger-response-lost'; Severity = 'medium'; Category = 'recovery' }
        @{ File = 'stage-modules/restore/azure-backup-vm.ps1'; Id = 'restore-job-ambiguous'; Severity = 'medium'; Category = 'recovery' }
        @{ File = 'stage-modules/restore/azure-backup-vm.ps1'; Id = 'cleanup-failed'; Severity = 'high'; Category = 'recovery' }
        @{ File = 'stage-modules/restore/azure-backup-vm.ps1'; Id = 'restore-item-failed'; Severity = 'medium'; Category = 'recovery' }
        @{ File = 'stage-modules/restore/azure-backup-disk.ps1'; Id = 'restore-completed-with-warnings'; Severity = 'medium'; Category = 'recovery' }
        @{ File = 'stage-modules/restore/azure-backup-files.ps1'; Id = 'restore-completed-with-warnings'; Severity = 'medium'; Category = 'recovery' }
        @{ File = 'stage-modules/restore/azure-backup-blob.ps1'; Id = 'blob-restore-warnings'; Severity = 'medium'; Category = 'recovery' }
        @{ File = 'stage-modules/restore/azure-backup-blob.ps1'; Id = 'blob-target-account-left'; Severity = 'high'; Category = 'recovery' }
        @{ File = 'stage-modules/restore/azure-backup-blob.ps1'; Id = 'blob-operational-range'; Severity = 'info'; Category = 'recovery' }
        @{ File = 'lib/AzureBackupRecoveryPoint.psm1'; Id = 'snapshot-retention-expired'; Severity = 'info'; Category = 'recovery' }
        @{ File = 'lib/AzureBackupRecoveryPoint.psm1'; Id = 'tier-changed'; Severity = 'info'; Category = 'recovery' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' '_common.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'SuiteSupport.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'coherence' 'RecordedCalls.ps1')
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:DrDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline'
    $script:ProviderId = @('azure-backup-blob', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-vm')
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState
    foreach ($name in @('ScanEngine.Common', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'RestoreRole', 'AzureBackupRest', 'RestoreWarmShell', 'RestoreWaves', 'StageModule.Common')) {
        Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop
    }
    # The cleanup path polls every five seconds for the 404 after a removal; the world shortens it (the one place that the module lets a test set).
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0; DefaultBudgetSeconds = 60 } }
    $global:CoherenceSleeps = 0
    Mock Start-Sleep -MockWith {
        $global:CoherenceSleeps++
        if ($global:CoherenceSleeps -gt 20000) { throw 'A provider slept more than 20000 times: a wait that does not end.' }
    }
    Mock Start-Sleep -ModuleName AzureBackupRest -MockWith {}
    Mock Start-Sleep -ModuleName RestoreRole -MockWith {}

    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:DrDir 'schema' 'restored-ref.schema.json'))
    $script:Run = @{}
    foreach ($provider in $script:ProviderId) { $script:Run[$provider] = @(Get-SuiteScenarioResult -Provider $provider -RepoRoot $script:RepoRoot -Work (Join-Path $TestDrive 'suite')) }

    function Get-RunOf {
        param([Parameter(Mandatory)][string]$Provider, [Parameter(Mandatory)][string]$Kind)
        @($script:Run[$Provider] | Where-Object { $_.Kind -ceq $Kind -and $null -ne $_.Result })
    }

    # Whether a text declares a finding with a severity and a category on one line, in one of the three forms that the scripts use: a hashtable of a table, a record of the provider
    # and a rule of the library.
    function Test-FindingDeclared {
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Severity, [Parameter(Mandatory)][string]$Category)
        $id = [regex]::Escape($Id)
        $severity = [regex]::Escape($Severity)
        $category = [regex]::Escape($Category)
        $form = @(
            "'$id'\s*=\s*@\{\s*Severity = '$severity'; Category = '$category'\s*\}"
            "id = '$id'; severity = '$severity'; category = '$category'"
            "FindingRule\['$id'\]\s*=\s*@\{\s*Severity = '$severity'; Category = '$category'\s*\}"
        )
        foreach ($pattern in $form) { if ([regex]::IsMatch($Text, $pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $true } }
        $false
    }
}

AfterAll {
    Remove-Variable -Name CoherenceSleeps -Scope Global -ErrorAction SilentlyContinue
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    [System.AppContext]::SetData('ForgeProviderSuiteClock', $null)
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'a completed restore of each provider reports the point, its tier and its refs alike' {

    It 'runs a completed scenario and an unavailable one for <Provider>' -ForEach $script:ProviderRow {
        @(Get-RunOf -Provider $Provider -Kind 'completed').Count | Should -BeGreaterThan 0
        @(Get-RunOf -Provider $Provider -Kind 'unavailable').Count | Should -BeGreaterThan 0
    }

    It 'gives every restoredRefs entry of <Provider> that validates against restored-ref.schema.json, names the point of the result and a vault that starts the id of the point' -ForEach $script:ProviderRow {
        $run = @(Get-RunOf -Provider $Provider -Kind 'completed')[0]
        $ref = @($run.Result.restoredRefs)
        $ref.Count | Should -BeGreaterThan 0
        foreach ($entry in $ref) {
            (ConvertTo-Json -InputObject $entry -Depth 10 -Compress) | Test-Json -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeTrue -Because "the entry $($entry.kind) of $Provider"
            $entry.restorePointId | Should -BeExactly $run.Result.recoveryPoint.id
            $entry.sourceVaultId | Should -Not -BeNullOrEmpty
            ([string]$entry.restorePointId).StartsWith([string]$entry.sourceVaultId + '/', [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue -Because 'the id of the point starts with the id of its vault'
            if ($run.VaultId.Length -gt 0) { [string]$entry.sourceVaultId | Should -BeExactly $run.VaultId }
        }
    }

    It 'reports the tier and the native word of the point on the completed result of <Provider>' -ForEach $script:ProviderRow {
        $result = @(Get-RunOf -Provider $Provider -Kind 'completed')[0].Result
        @('snapshot', 'vault', 'pitr', 'replica', 'repository', 'unknown') | Should -Contain $result.recoveryPoint.tier
        $result.recoveryPoint.PSObject.Properties.Name | Should -Contain 'tierNative'
        [string]$result.recoveryPoint.tierNative | Should -Not -BeNullOrEmpty
    }

    It 'ends an unavailable pre-flight of <Provider> with no recovery point and none of the four timings' -ForEach $script:ProviderRow {
        foreach ($run in @(Get-RunOf -Provider $Provider -Kind 'unavailable')) {
            $run.Result.recoveryPoint | Should -BeNullOrEmpty -Because $run.Name
            foreach ($name in @('requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt')) { $run.Result.$name | Should -BeNullOrEmpty -Because "$name of $($run.Name)" }
            @($run.Result.cleanupRefs).Count | Should -Be 0 -Because 'an unavailable pre-flight creates nothing'
        }
    }
}

Describe 'the findings carry the severity and the category of their table' {

    It 'declares <Id> with <Severity> and <Category> in <File>' -ForEach $script:FindingRow {
        Test-FindingDeclared -Text ([System.IO.File]::ReadAllText((Join-Path $script:DrDir $File))) -Id $Id -Severity $Severity -Category $Category | Should -BeTrue
    }

    It 'finds a finding that is declared with another severity, another category or not at all, in each of the three forms (the proof of the scan on made-up text)' {
        $table = "'cleanup-failed'             = @{ Severity = 'high'; Category = 'recovery' }"
        $record = "`$finding = [pscustomobject][ordered]@{ id = 'blob-operational-range'; severity = 'info'; category = 'recovery'; title = 'x' }"
        $rule = "`$script:FindingRule['tier-changed'] = @{ Severity = 'info'; Category = 'recovery' }"
        (Test-FindingDeclared -Text $table -Id 'cleanup-failed' -Severity 'high' -Category 'recovery') | Should -BeTrue
        (Test-FindingDeclared -Text $table -Id 'cleanup-failed' -Severity 'medium' -Category 'recovery') | Should -BeFalse
        (Test-FindingDeclared -Text $table -Id 'cleanup-failed' -Severity 'high' -Category 'advisory') | Should -BeFalse
        (Test-FindingDeclared -Text $table -Id 'other' -Severity 'high' -Category 'recovery') | Should -BeFalse
        (Test-FindingDeclared -Text $record -Id 'blob-operational-range' -Severity 'info' -Category 'recovery') | Should -BeTrue
        (Test-FindingDeclared -Text $record -Id 'blob-operational-range' -Severity 'high' -Category 'recovery') | Should -BeFalse
        (Test-FindingDeclared -Text $rule -Id 'tier-changed' -Severity 'info' -Category 'recovery') | Should -BeTrue
        (Test-FindingDeclared -Text $rule -Id 'tier-changed' -Severity 'info' -Category 'advisory') | Should -BeFalse
    }
}
