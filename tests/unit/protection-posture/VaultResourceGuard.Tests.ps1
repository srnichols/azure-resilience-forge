#Requires -Version 7.4
#Requires -Modules Pester

# the vault-resource-guard module (src/scripts/dr-pipeline/stage-modules/protect/vault-resource-guard.ps1). The block between the skeleton markers is
# the same text in the five vault security modules and is tested once, in depth, in VaultImmutability.Tests.ps1 (the last Describe of VaultImmutability.Tests.ps1 compares the copies byte for byte); this file tests the matrix of the check registry for the Resource Guard, the one read beyond the facts (the GET of a Backup vault whose proxies
# could not be read) and the wiring of the module (its id, its artifact, its checks). The findings are built by the REAL New-PostureFinding (the kit forwards the
# call), the baseline is the shipped one as the real reader returns it, and one block reads the real answer of Get-VaultFacts and validates the artifact against the real schema.
# What it guards: no guard gives association (the baseline severity); a guard in the vault's subscription gives isolation (the variant same-subscription of the baseline), an
# isolation that is unknown is capped at info (the variant unknown), a guard in another subscription or tenant gives nothing; a Backup vault with a guard state Unknown falls back
# to isVaultProtectedByResourceGuard, one GET and nothing else; an unknown value, a read error and a denied read are never a pass; a check that the baseline does not list is
# not evaluated.

BeforeDiscovery {
    $script:IsolationCase = @(
        @{ Isolation = 'same-subscription'; Severity = 'medium' }
        @{ Isolation = 'unknown'; Severity = 'info' }
        @{ Isolation = 'different-subscription'; Severity = 'none' }
        @{ Isolation = 'different-tenant-inferred'; Severity = 'none' }
    )
    $script:BadIsolationCase = @(
        @{ Case = 'another letter case'; Value = 'Different-Subscription' }
        @{ Case = 'a trailing space'; Value = 'same-subscription ' }
        @{ Case = 'a zero-width space'; Value = ('different-subscription' + [char]0x200B) }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'a number'; Value = 5 }
    )
    $script:BadStateCase = @(
        @{ Case = 'Unknown for a Recovery Services vault'; Value = 'Unknown' }
        @{ Case = 'another letter case'; Value = 'enabled' }
        @{ Case = 'a trailing space'; Value = 'None ' }
        @{ Case = 'a zero-width space'; Value = ('Enabled' + [char]0x200B) }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'a number'; Value = 5 }
    )
    $script:ReadErrorCase = @(
        @{ Case = 'a denied read'; Entry = @('rbac'); Reason = 'rbac' }
        @{ Case = 'a timeout'; Entry = @('timeout'); Reason = 'timeout' }
        @{ Case = 'a read error that no word names'; Entry = @('boom'); Reason = 'engine-error' }
        @{ Case = 'a denied read and a timeout (timeout wins)'; Entry = @('rbac', 'timeout'); Reason = 'timeout' }
        @{ Case = 'a timeout and a denied read (timeout wins)'; Entry = @('timeout', 'rbac'); Reason = 'timeout' }
    )
    $script:MergeCase = @(
        foreach ($read in $script:ReadErrorCase) {
            @{ Case = 'an isolation that is not understood'; Entry = $read.Entry; Reason = $read.Reason }
        }
    )
    $script:MergeReadCase = @(
        @{ Current = 'a denied read'; Entry = @('rbac'); Kind = 'denied'; Reason = 'rbac' }
        @{ Current = 'a denied read'; Entry = @('rbac'); Kind = 'deadline'; Reason = 'timeout' }
        @{ Current = 'a denied read'; Entry = @('rbac'); Kind = 'server-error'; Reason = 'rbac' }
        @{ Current = 'a timeout'; Entry = @('timeout'); Kind = 'denied'; Reason = 'timeout' }
        @{ Current = 'a timeout'; Entry = @('timeout'); Kind = 'deadline'; Reason = 'timeout' }
        @{ Current = 'a timeout'; Entry = @('timeout'); Kind = 'server-error'; Reason = 'timeout' }
        @{ Current = 'a denied read and a timeout'; Entry = @('rbac', 'timeout'); Kind = 'denied'; Reason = 'timeout' }
        @{ Current = 'a denied read and a timeout'; Entry = @('rbac', 'timeout'); Kind = 'server-error'; Reason = 'timeout' }
        @{ Current = 'a read error that no word names'; Entry = @('boom'); Kind = 'denied'; Reason = 'rbac' }
        @{ Current = 'a read error that no word names'; Entry = @('boom'); Kind = 'deadline'; Reason = 'timeout' }
        @{ Current = 'a read error that no word names'; Entry = @('boom'); Kind = 'server-error'; Reason = 'engine-error' }
    )
    $script:FallbackCase = @(
        @{ Answer = 'backup-guard-true'; Association = 'none'; Isolation = 'info'; Text = 'a guard (the isolation is not known)' }
        @{ Answer = 'backup-guard-false'; Association = 'high'; Isolation = 'none'; Text = 'no guard' }
    )
    $script:FallbackFailureCase = @(
        @{ Case = 'the member is absent'; Answer = 'backup-guard-absent'; Reason = 'engine-error' }
        @{ Case = 'the answer has no properties member'; Answer = 'no-properties'; Reason = 'engine-error' }
        @{ Case = 'the member is a text'; Answer = 'a-text'; Reason = 'engine-error' }
        @{ Case = 'the answer is not an object'; Answer = 'plain'; Reason = 'engine-error' }
    )
    $script:FallbackThrowCase = @(
        @{ Case = 'a denied read'; Kind = 'denied'; Reason = 'rbac' }
        @{ Case = 'an unauthorized read'; Kind = 'unauthorized'; Reason = 'rbac' }
        @{ Case = 'a server error'; Kind = 'server-error'; Reason = 'engine-error' }
        @{ Case = 'a plain error'; Kind = 'plain'; Reason = 'engine-error' }
    )
    $script:BadVaultIdCase = @(
        @{ Case = 'a subscription that is no guid'; Id = '/subscriptions/not-a-guid/resourceGroups/rg-fixture/providers/Microsoft.DataProtection/backupVaults/bv-fixture-01' }
        @{ Case = 'a quote'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.DataProtection/backupVaults/bv'fixture" }
        @{ Case = 'a query'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.DataProtection/backupVaults/bv-fixture-01?x=1' }
        @{ Case = 'a parenthesis in the resource group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg(1)/providers/Microsoft.DataProtection/backupVaults/bv-fixture-01' }
        @{ Case = 'a percent sign'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.DataProtection/backupVaults/bv%2f01' }
        @{ Case = 'a trailing path'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.DataProtection/backupVaults/bv-fixture-01/backupInstances/x' }
        @{ Case = 'another resource type'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.Storage/storageAccounts/stfixture01' }
    )
    $script:LimitIdCase = @(
        foreach ($row in @(
                @{ Case = 'a resource group name of 90 characters'; Group = ('r' * 90); Name = 'bv-fixture-01'; Reads = $true; End = '' }
                @{ Case = 'a resource group name of 91 characters'; Group = ('r' * 91); Name = 'bv-fixture-01'; Reads = $false; End = '' }
                @{ Case = 'a resource group name with a dot, an underscore and a hyphen'; Group = 'rg_a.b-c'; Name = 'bv-fixture-01'; Reads = $true; End = '' }
                @{ Case = 'a vault name of 2 characters'; Group = 'rg-fixture'; Name = 'bv'; Reads = $true; End = '' }
                @{ Case = 'a vault name of 1 character'; Group = 'rg-fixture'; Name = 'b'; Reads = $false; End = '' }
                @{ Case = 'a vault name of 50 characters'; Group = 'rg-fixture'; Name = ('v' * 50); Reads = $true; End = '' }
                @{ Case = 'a vault name of 51 characters'; Group = 'rg-fixture'; Name = ('v' * 51); Reads = $false; End = '' }
                @{ Case = 'a line feed at the end'; Group = 'rg-fixture'; Name = 'bv-fixture-01'; Reads = $false; End = "`n" }
            )) {
            @{ Case = $row.Case; Reads = $row.Reads; Id = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/' + $row.Group + '/providers/Microsoft.DataProtection/backupVaults/' + $row.Name + $row.End) }
        }
    )
    # The reasons that Get-VaultFacts writes in the coverage of its answer: timeout, rbac, engine-error and vault-limit for a partial one; rbac, timeout, engine-error and
    # no-vaults-found for an unavailable one. The module keeps a reason that is one of them for the state of the coverage; a reason in another spelling (another
    # letter case, an empty text, no reason at all) and any other word, the reason of the other state included, is engine-error and is never passed on.
    $script:FactsReasonCase = @(
        foreach ($word in @('timeout', 'rbac', 'engine-error', 'vault-limit')) { @{ Case = "a partial coverage with the reason $word keeps it"; CoverageState = 'partial'; Word = $word; Expect = $word } }
        foreach ($word in @('rbac', 'timeout', 'engine-error', 'no-vaults-found')) { @{ Case = "an unavailable coverage with the reason $word keeps it"; CoverageState = 'unavailable'; Word = $word; Expect = $word } }
        foreach ($coverageState in @('partial', 'unavailable')) {
            $other = if ($coverageState -ceq 'partial') { 'no-vaults-found' } else { 'vault-limit' }
            $capital = if ($coverageState -ceq 'partial') { @('Timeout', 'TIMEOUT') } else { @('Rbac', 'RBAC') }
            @{ Case = "a $coverageState coverage with the reason foo is engine-error"; CoverageState = $coverageState; Word = 'foo'; Expect = 'engine-error' }
            foreach ($written in $capital) { @{ Case = "a $coverageState coverage with the reason written '$written' is engine-error"; CoverageState = $coverageState; Word = $written; Expect = 'engine-error' } }
            @{ Case = "a $coverageState coverage with an empty reason is engine-error"; CoverageState = $coverageState; Word = ''; Expect = 'engine-error' }
            @{ Case = "a $coverageState coverage with no reason is engine-error"; CoverageState = $coverageState; Word = $null; Expect = 'engine-error' }
            @{ Case = "a $coverageState coverage with the reason of the other state ($other) is engine-error"; CoverageState = $coverageState; Word = $other; Expect = 'engine-error' }
        }
    )
    # A read error of a vault is one of the words that Get-VaultFacts writes (rbac, timeout) or any other word, which is engine-error; another spelling of a word is no word of the facts, so it
    # is engine-error as well and never the reason that its letters spell.
    $script:ReadErrorWordCase = @(
        @{ Case = 'RBAC'; Entry = @('RBAC') }
        @{ Case = 'Rbac'; Entry = @('Rbac') }
        @{ Case = 'TIMEOUT'; Entry = @('TIMEOUT') }
        @{ Case = 'Timeout'; Entry = @('Timeout') }
        @{ Case = 'rbac followed by a zero-width space'; Entry = @(('rbac' + [char]0x200B)) }
        @{ Case = 'timeout followed by a zero-width space'; Entry = @(('timeout' + [char]0x200B)) }
        @{ Case = 'RBAC as the reason of an object'; Entry = @([pscustomobject]@{ reason = 'RBAC' }) }
        @{ Case = 'TIMEOUT as the reason of an object'; Entry = @([pscustomobject]@{ reason = 'TIMEOUT' }) }
    )
    # The facts library says why it is partial and a vault says why it failed: the reason of the result is the first of timeout, rbac, engine-error and vault-limit that either holds.
    $script:FactsVersusVaultCase = @(
        @{ Case = 'the facts timed out and a vault was denied'; FactsReason = 'timeout'; Entry = @('rbac'); Reason = 'timeout' }
        @{ Case = 'the facts timed out and a vault failed with an error that no word names'; FactsReason = 'timeout'; Entry = @('boom'); Reason = 'timeout' }
        @{ Case = 'the facts were denied and a vault failed with an error that no word names'; FactsReason = 'rbac'; Entry = @('boom'); Reason = 'rbac' }
        @{ Case = 'the facts were denied and a vault timed out'; FactsReason = 'rbac'; Entry = @('timeout'); Reason = 'timeout' }
        @{ Case = 'the facts failed with an error that no word names and a vault was denied'; FactsReason = 'engine-error'; Entry = @('rbac'); Reason = 'rbac' }
        @{ Case = 'the facts hit the vault limit and a vault was denied'; FactsReason = 'vault-limit'; Entry = @('rbac'); Reason = 'rbac' }
        @{ Case = 'the facts hit the vault limit and a vault failed with an error that no word names'; FactsReason = 'vault-limit'; Entry = @('boom'); Reason = 'engine-error' }
    )
    # The type of a vault is one of two words, the type of a Recovery Services vault and the type of a Backup vault, and it is compared ordinally like every service word: another letter case, a
    # text that is no type, an empty text, a number and a type that is missing make the vault Unknown, a failed unit (engine-error) that no finding is made from and that the artifact leaves out
    # (its schema lists the two types and is closed). A vault of a documented type is judged.
    $script:VaultTypeCase = @(
        @{ Case = 'a Recovery Services vault, written as documented, is judged'; Fixture = 'facts-recovery-services.json'; TypeWord = 'Microsoft.RecoveryServices/vaults'; Judged = $true }
        @{ Case = 'a Backup vault, written as documented, is judged'; Fixture = 'facts-backup-vault-synthetic.json'; TypeWord = 'Microsoft.DataProtection/backupVaults'; Judged = $true }
        @{ Case = 'a Recovery Services vault whose type is in lower case is Unknown, a failed unit'; Fixture = 'facts-recovery-services.json'; TypeWord = 'microsoft.recoveryservices/vaults'; Judged = $false }
        @{ Case = 'a Recovery Services vault whose type is in upper case is Unknown, a failed unit'; Fixture = 'facts-recovery-services.json'; TypeWord = 'MICROSOFT.RECOVERYSERVICES/VAULTS'; Judged = $false }
        @{ Case = 'a Recovery Services vault whose type is followed by a space is Unknown, a failed unit'; Fixture = 'facts-recovery-services.json'; TypeWord = 'Microsoft.RecoveryServices/vaults '; Judged = $false }
        @{ Case = 'a Recovery Services vault whose type is followed by a zero-width space is Unknown, a failed unit'; Fixture = 'facts-recovery-services.json'; TypeWord = ('Microsoft.RecoveryServices/vaults' + [char]0x200B); Judged = $false }
        @{ Case = 'a Backup vault whose type is in lower case is Unknown, a failed unit'; Fixture = 'facts-backup-vault-synthetic.json'; TypeWord = 'microsoft.dataprotection/backupvaults'; Judged = $false }
        @{ Case = 'a Backup vault whose type is in upper case is Unknown, a failed unit'; Fixture = 'facts-backup-vault-synthetic.json'; TypeWord = 'MICROSOFT.DATAPROTECTION/BACKUPVAULTS'; Judged = $false }
        @{ Case = 'a Backup vault whose type is followed by a space is Unknown, a failed unit'; Fixture = 'facts-backup-vault-synthetic.json'; TypeWord = 'Microsoft.DataProtection/backupVaults '; Judged = $false }
        @{ Case = 'a Backup vault whose type is followed by a zero-width space is Unknown, a failed unit'; Fixture = 'facts-backup-vault-synthetic.json'; TypeWord = ('Microsoft.DataProtection/backupVaults' + [char]0x200B); Judged = $false }
        @{ Case = 'a vault of the type Foo is Unknown, a failed unit'; Fixture = 'facts-recovery-services.json'; TypeWord = 'Foo'; Judged = $false }
        @{ Case = 'a vault of an empty type is Unknown, a failed unit'; Fixture = 'facts-recovery-services.json'; TypeWord = ''; Judged = $false }
        @{ Case = 'a vault whose type is a number is Unknown, a failed unit'; Fixture = 'facts-recovery-services.json'; TypeWord = 5; Judged = $false }
        @{ Case = 'a vault that carries no type is Unknown, a failed unit'; Fixture = 'facts-recovery-services.json'; TypeWord = '<missing>'; Judged = $false }
    )
    # The artifact is closed (posture-module-artifact.schema.json), and the two members of the resourceGuard fact are each one of their documented words, whatever the facts library says: the state
    # Enabled, None or Unknown, the isolation same-subscription, different-subscription, different-tenant-inferred or unknown. A word that is not documented (another letter case, a text that is
    # no word, an empty text, a number or a boolean, null, a member that is missing) is written as the unknown word and the vault is a failed unit, partial(engine-error), whether or not the
    # module reads that word for a finding (the isolation is read for an Enabled guard only). Written is what the artifact holds at the
    # member; Failed is 1 when the vault is a failed unit.
    $wrongWord = @(
        @{ Label = "'Foo'"; Value = 'Foo' }
        @{ Label = 'an empty text'; Value = '' }
        @{ Label = 'a number'; Value = 5 }
        @{ Label = 'a boolean'; Value = $true }
        @{ Label = 'null'; Value = $null }
    )
    $script:ArtifactMemberCase = @(
        foreach ($word in @('None', 'Enabled', 'Unknown')) {
            @{ Case = "state $word is documented and is written as it is"; Member = 'state'; Change = @{ 'resourceGuard.state' = $word }; Remove = @(); Written = $word; Failed = [int]($word -ceq 'Unknown') }
            @{ Case = "state '$($word.ToLowerInvariant())' is not the word ${word}: written Unknown"; Member = 'state'; Change = @{ 'resourceGuard.state' = $word.ToLowerInvariant() }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        foreach ($wrong in $wrongWord) {
            @{ Case = "state $($wrong.Label) is no word: written Unknown"; Member = 'state'; Change = @{ 'resourceGuard.state' = $wrong.Value }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        @{ Case = 'state that the fact does not carry is no word: written Unknown'; Member = 'state'; Change = @{}; Remove = @('resourceGuard.state'); Written = 'Unknown'; Failed = 1 }
        foreach ($word in @('same-subscription', 'different-subscription', 'different-tenant-inferred', 'unknown')) {
            @{ Case = "isolation $word is documented and is written as it is"; Member = 'isolation'; Change = @{ 'resourceGuard.isolation' = $word }; Remove = @(); Written = $word; Failed = 0 }
            @{ Case = "isolation '$($word.ToUpperInvariant())' is not the word ${word}: written unknown"; Member = 'isolation'; Change = @{ 'resourceGuard.isolation' = $word.ToUpperInvariant() }; Remove = @(); Written = 'unknown'; Failed = 1 }
        }
        foreach ($wrong in $wrongWord) {
            @{ Case = "isolation $($wrong.Label) is no word: written unknown"; Member = 'isolation'; Change = @{ 'resourceGuard.isolation' = $wrong.Value }; Remove = @(); Written = 'unknown'; Failed = 1 }
        }
        @{ Case = 'isolation that the fact does not carry is no word: written unknown'; Member = 'isolation'; Change = @{}; Remove = @('resourceGuard.isolation'); Written = 'unknown'; Failed = 1 }
        @{ Case = "isolation 'Foo' of a guard that is Enabled (the word is read) is written unknown"; Member = 'isolation'; Change = @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = 'Foo' }; Remove = @(); Written = 'unknown'; Failed = 1 }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'protection-posture' '_common.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'vault-security' 'VaultSecurityTestKit.ps1')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $libFolder = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    foreach ($libName in 'ScanJson', 'ScanEngine.Common', 'ScanQuery', 'StageModule.Common', 'StageProfile', 'StageOrchestrator') { Import-Module (Join-Path $libFolder "$libName.psm1") }
    Import-VaultSecurityRealLibrary -RepoRoot $script:RepoRoot
    $script:StubState = Install-PostureStubs
    $script:VaultTest = New-VaultSecurityTestState
    Register-VaultSecurityMock
    $script:Path = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'vault-resource-guard.ps1'
    $script:BackupId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.DataProtection/backupVaults/bv-fixture-01'
    $script:BackupUri = $script:BackupId + '?api-version=2026-07-01'

    function Invoke-Case {
        param([AllowNull()][object]$Facts = $null, [hashtable]$Option = @{}, [AllowNull()][pscustomobject]$Manifest = $null, [switch]$PassWhatIf)
        Invoke-VaultSecurityCase -Path $script:Path -Root $TestDrive -Facts $Facts -Option $Option -Manifest $Manifest -PassWhatIf:$PassWhatIf
    }

    function Get-Finding {
        param([Parameter(Mandatory)][pscustomobject]$Run, [string]$Check = '')
        , (Get-VaultSecurityFinding -Run $Run -Check $Check)
    }

    function New-Guard {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Change = @{}, [string]$Name = 'facts-recovery-services.json', [object[]]$ReadError = @())
        New-VaultSecurityFacts -Name $Name -Change $Change -ReadError $ReadError
    }

    # A Backup vault whose proxies could not be read: the guard state is Unknown, and the read error says why.
    function New-DeniedBackupVault {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([object[]]$ReadError = @('rbac'))
        New-VaultSecurityFacts -Name 'facts-backup-vault-synthetic.json' -Change @{ 'resourceGuard.state' = 'Unknown'; 'resourceGuard.isolation' = 'unknown' } -ReadError $ReadError
    }

    function Use-GuardAnswer {
        param([Parameter(Mandatory)][AllowNull()][object]$Answer)
        $VaultTest.RestRoute = @(@{ Prefix = $script:BackupUri; Answer = $Answer })
    }
}

AfterAll {
    Uninstall-PostureStubs -State $script:StubState
    Remove-VaultSecurityOwnModule -RepoRoot $script:RepoRoot -Before $script:ModulesBefore
}

Describe 'vault-resource-guard: the association check' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reports a vault with no Resource Guard with the severity of the baseline, high' {
        $run = Invoke-Case
        $run.Count | Should -Be 1
        $finding = Get-Finding -Run $run
        $finding.Count | Should -Be 1
        $finding[0].id | Should -BeExactly 'vault-resource-guard.association'
        $finding[0].severity | Should -BeExactly 'high'
        $finding[0].category | Should -BeExactly 'posture'
        $finding[0].resourceRef | Should -Match '/vaults/rsv-fixture-01\z'
        $finding[0].remediation.Length | Should -BeGreaterThan 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 1
    }

    It 'takes the severity from the baseline and not from a number of its own' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-resource-guard.association' = @{ severity = 'critical' } }
        (Get-Finding -Run (Invoke-Case) -Check 'vault-resource-guard.association')[0].severity | Should -BeExactly 'critical'
    }

    It 'reports nothing for a vault that has a guard in another subscription' {
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = 'different-subscription' })
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'does not judge the isolation of a vault that has no guard' {
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.state' = 'None'; 'resourceGuard.isolation' = 'same-subscription' })
        $finding = Get-Finding -Run $run
        $finding.Count | Should -Be 1
        $finding[0].id | Should -BeExactly 'vault-resource-guard.association'
    }

    It 'does not evaluate an association check that the baseline does not list' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-resource-guard.association')
        $run = Invoke-Case
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'reads a baseline whose checks are held in an object as it reads one that holds them in a dictionary' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -AsObject
        (Get-Finding -Run (Invoke-Case) -Check 'vault-resource-guard.association')[0].severity | Should -BeExactly 'high'
    }

    It 'passes the state as the detail of the finding, and the library puts it in the title' {
        $run = Invoke-Case
        $VaultTest.FindingCall[0].Detail | Should -BeExactly 'state None'
        (Get-Finding -Run $run)[0].title | Should -Match '\(state None\)\z'
    }

    It 'makes no Azure call for a vault that the facts library read fully: the facts library reads, once' {
        [void](Invoke-Case)
        [void](Invoke-Case -Facts (New-VaultSecurityFacts -Name 'facts-backup-vault-synthetic.json'))
        $VaultTest.AzureCall.Count | Should -Be 0
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
        Should -Invoke Invoke-ScanAzGraph -Times 0 -Exactly
    }

    It 'does not cap the finding of a Backup vault in a preview region of soft delete: the preview rule belongs to soft delete (no guard stays high)' {
        $facts = New-VaultSecurityFacts -Name 'facts-backup-vault-synthetic.json' -Change @{ 'resourceGuard.state' = 'None'; 'resourceGuard.isolation' = 'unknown' }
        $facts.vaults[0].facts.softDelete.previewRegion | Should -BeTrue
        $run = Invoke-Case -Facts $facts
        $VaultTest.FindingCall[0].Preview | Should -BeFalse
        (Get-Finding -Run $run -Check 'vault-resource-guard.association')[0].severity | Should -BeExactly 'high'
    }
}

Describe 'vault-resource-guard: the isolation check' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reports a guard whose isolation is <Isolation> with the severity <Severity>' -ForEach $script:IsolationCase {
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = $Isolation })
        $finding = Get-Finding -Run $run
        if ($Severity -ceq 'none') { $finding.Count | Should -Be 0 }
        else {
            $finding.Count | Should -Be 1
            $finding[0].id | Should -BeExactly 'vault-resource-guard.isolation'
            $finding[0].severity | Should -BeExactly $Severity
        }
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'takes the severity of same-subscription from its variant in the baseline, and lowers an unknown isolation to info whatever the baseline says' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-resource-guard.isolation' = @{ severityByDetail = @{ 'same-subscription' = 'critical'; unknown = 'critical' } } }
        $same = New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = 'same-subscription' }
        $unknown = New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = 'unknown' }
        (Get-Finding -Run (Invoke-Case -Facts $same))[0].severity | Should -BeExactly 'critical'
        (Get-Finding -Run (Invoke-Case -Facts $unknown))[0].severity | Should -BeExactly 'info'
    }

    It 'takes the severity of the check for a baseline that holds no variant: same-subscription is critical, and an unknown isolation is still info' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-resource-guard.isolation' = @{ severity = 'critical'; severityByDetail = $null } }
        $same = New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = 'same-subscription' }
        $unknown = New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = 'unknown' }
        (Get-Finding -Run (Invoke-Case -Facts $same))[0].severity | Should -BeExactly 'critical'
        (Get-Finding -Run (Invoke-Case -Facts $unknown))[0].severity | Should -BeExactly 'info'
    }

    It 'passes the word of the isolation as the detail, so that the library takes the severity of that variant: <Isolation>' -ForEach @(
        @{ Isolation = 'same-subscription'; Severity = 'medium' }
        @{ Isolation = 'unknown'; Severity = 'info' }
    ) {
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = $Isolation })
        $VaultTest.FindingCall[0].Detail | Should -BeExactly $Isolation
        $finding = Get-Finding -Run $run -Check 'vault-resource-guard.isolation'
        $finding[0].severity | Should -BeExactly $Severity
        $finding[0].title | Should -Match ('\(' + $Isolation + '\)\z')
    }

    It 'does not evaluate an isolation check that the baseline does not list' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-resource-guard.isolation')
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = 'same-subscription' })
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'does not pass an isolation that is <Case>: the vault is failed, with coverage partial and no finding' -ForEach $script:BadIsolationCase {
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = $Value })
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }
}

Describe 'vault-resource-guard: a value that is not understood, a read error and a denied read are never a pass' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'counts a Recovery Services vault whose state is <Case> as failed, with coverage partial and no finding, and reads nothing more' -ForEach $script:BadStateCase {
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.state' = $Value })
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $run.Result.coverage.scope.inspected | Should -Be 0
        (Get-Finding -Run $run).Count | Should -Be 0
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'counts a vault without the fact <Remove> as failed, with coverage partial' -ForEach @(@{ Remove = 'resourceGuard' }, @{ Remove = 'resourceGuard.state' }) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Remove @($Remove))
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'counts a vault with <Case> as failed with the reason <Reason>, and still reports what was read' -ForEach $script:ReadErrorCase {
        $run = Invoke-Case -Facts (New-Guard -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 1
    }

    It 'keeps the more important failure of a vault that has <Case> and a read error: the reason is <Reason>' -ForEach $script:MergeCase {
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.state' = 'Enabled'; 'resourceGuard.isolation' = 'Bogus' } -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
    }

    It 'keeps going when one vault of three fails: two are inspected and one failed' {
        $facts = New-VaultSecurityFacts -Count 3
        $facts.vaults[1].facts.resourceGuard.state = 'Unknown'
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.scope.total | Should -Be 3
        $run.Result.coverage.scope.inspected | Should -Be 2
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 2
    }

    It 'gives the reason timeout when one vault was denied and another timed out, whichever comes first: <Case>' -ForEach @(
        @{ Case = 'the denied vault first'; First = 'rbac'; Second = 'timeout'; Failed = 1; TimedOut = 1 }
        @{ Case = 'the vault that timed out first (the vault after it is not read)'; First = 'timeout'; Second = 'rbac'; Failed = 0; TimedOut = 2 }
    ) {
        $facts = New-VaultSecurityFacts -Count 2
        $facts.vaults[0].readErrors = [object[]]@($First)
        $facts.vaults[1].readErrors = [object[]]@($Second)
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'timeout'
        $run.Result.coverage.scope.total | Should -Be 2
        $run.Result.coverage.scope.failed | Should -Be $Failed
        $run.Result.coverage.scope.timedOut | Should -Be $TimedOut
    }
}

Describe 'vault-resource-guard: a Backup vault whose proxies could not be read falls back to isVaultProtectedByResourceGuard' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reads the vault once, with a GET of its id and the api-version 2026-07-01, and takes <Text> from <Answer>' -ForEach $script:FallbackCase {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case $Answer)
        $run = Invoke-Case -Facts (New-DeniedBackupVault -ReadError @())
        $VaultTest.AzureCall.Count | Should -Be 1
        $VaultTest.AzureCall[0].Kind | Should -BeExactly 'rest'
        $VaultTest.AzureCall[0].Method | Should -BeExactly 'GET'
        $VaultTest.AzureCall[0].Uri | Should -BeExactly $script:BackupUri
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $associationFinding = Get-Finding -Run $run -Check 'vault-resource-guard.association'
        $isolationFinding = Get-Finding -Run $run -Check 'vault-resource-guard.isolation'
        if ($Association -ceq 'none') { $associationFinding.Count | Should -Be 0 } else { $associationFinding[0].severity | Should -BeExactly $Association }
        if ($Isolation -ceq 'none') { $isolationFinding.Count | Should -Be 0 } else { $isolationFinding[0].severity | Should -BeExactly $Isolation }
    }

    It 'writes the state that it read, and not the unknown one, to the artifact' {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case 'backup-guard-true')
        $run = Invoke-Case -Facts (New-DeniedBackupVault -ReadError @())
        $run.Artifact.vaults[0].resourceGuard.state | Should -BeExactly 'Enabled'
        $run.Artifact.vaults[0].resourceGuard.isolation | Should -BeExactly 'unknown'
        ($run.Artifact.vaults[0].resourceGuard.PSObject.Properties.Name -join ',') | Should -BeExactly 'state,isolation'
    }

    It 'says in the detail of the association finding that the state came from isVaultProtectedByResourceGuard, within the 80 characters that the title keeps' {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case 'backup-guard-false')
        $run = Invoke-Case -Facts (New-DeniedBackupVault -ReadError @())
        $VaultTest.FindingCall[0].Detail | Should -Match 'isVaultProtectedByResourceGuard'
        $VaultTest.FindingCall[0].Detail.Length | Should -BeLessOrEqual 80
        (Get-Finding -Run $run -Check 'vault-resource-guard.association')[0].title | Should -Match 'isVaultProtectedByResourceGuard'
    }

    It 'passes the word unknown as the detail of the isolation finding of a guard that was read from the vault property' {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case 'backup-guard-true')
        $run = Invoke-Case -Facts (New-DeniedBackupVault -ReadError @())
        $VaultTest.FindingCall[0].Detail | Should -BeExactly 'unknown'
        (Get-Finding -Run $run -Check 'vault-resource-guard.isolation')[0].severity | Should -BeExactly 'info'
    }

    It 'keeps the vault failed when the proxy read was denied, and still reports the finding that the vault property gave' {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case 'backup-guard-false')
        $run = Invoke-Case -Facts (New-DeniedBackupVault)
        (Get-Finding -Run $run -Check 'vault-resource-guard.association')[0].severity | Should -BeExactly 'high'
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'rbac'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'does not pass a vault whose property gives no answer: <Case>' -ForEach $script:FallbackFailureCase {
        Use-GuardAnswer -Answer $(switch ($Answer) { 'a-text' { [pscustomobject]@{ properties = [pscustomobject]@{ isVaultProtectedByResourceGuard = 'true' } } } 'plain' { 'a text' } 'no-properties' { [pscustomobject]@{ id = 'x' } } default { Get-VaultSecurityAnswer -Group 'vaultProperties' -Case $Answer } })
        $run = Invoke-Case -Facts (New-DeniedBackupVault -ReadError @())
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'does not pass a vault whose read fails with <Case>: failed with the reason <Reason>' -ForEach $script:FallbackThrowCase {
        Use-GuardAnswer -Answer (New-VaultSecurityFailure -Kind $Kind)
        $run = Invoke-Case -Facts (New-DeniedBackupVault -ReadError @())
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'keeps the more important failure when the facts say <Current> and the read of the vault fails with <Kind>: the reason is <Reason>' -ForEach $script:MergeReadCase {
        Use-GuardAnswer -Answer (New-VaultSecurityFailure -Kind $Kind)
        $run = Invoke-Case -Facts (New-DeniedBackupVault -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
        $VaultTest.AzureCall.Count | Should -Be 1
    }

    It 'counts a vault whose read hits the deadline as timed out, and skips the vaults after it as timed out as well' {
        Use-GuardAnswer -Answer (New-VaultSecurityFailure -Kind 'deadline')
        $facts = New-DeniedBackupVault -ReadError @()
        $second = New-DeniedBackupVault -ReadError @()
        $second.vaults[0].id = $second.vaults[0].id.Replace('-01', '-02')
        $facts.vaults = @($facts.vaults[0], $second.vaults[0])
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'timeout'
        $run.Result.coverage.scope.timedOut | Should -Be 2
        $VaultTest.AzureCall.Count | Should -Be 1
    }

    It 'does not take the fallback for a Backup vault whose state is Unknown in another form: <Case>' -ForEach @(
        @{ Case = 'another letter case'; Word = 'unknown' }
        @{ Case = 'followed by a space'; Word = 'Unknown ' }
        @{ Case = 'with a zero-width space'; Word = ('Unknown' + [char]0x200B) }
    ) {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case 'backup-guard-true')
        $facts = New-VaultSecurityFacts -Name 'facts-backup-vault-synthetic.json' -Change @{ 'resourceGuard.state' = $Word; 'resourceGuard.isolation' = 'unknown' }
        $run = Invoke-Case -Facts $facts
        $VaultTest.AzureCall.Count | Should -Be 0
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'reads no vault whose id is not the strict form of a vault id: <Case>' -ForEach $script:BadVaultIdCase {
        $facts = New-DeniedBackupVault -ReadError @()
        $facts.vaults[0].id = $Id
        $run = Invoke-Case -Facts $facts
        $VaultTest.AzureCall.Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'reads a vault id at the limits of the strict form, and no other: <Case>' -ForEach $script:LimitIdCase {
        $facts = New-DeniedBackupVault -ReadError @()
        $facts.vaults[0].id = $Id
        $run = Invoke-Case -Facts $facts
        $VaultTest.AzureCall.Count | Should -Be $(if ($Reads) { 1 } else { 0 })
        if ($Reads) { $VaultTest.AzureCall[0].Uri | Should -BeExactly ($Id + '?api-version=2026-07-01') }
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'does not take the fallback for a Backup vault whose type is written in another letter case: the type is not a documented one, so the vault is failed and nothing is read' {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case 'backup-guard-false')
        $lower = New-DeniedBackupVault -ReadError @()
        $lower.vaults[0].type = 'microsoft.dataprotection/backupvaults'
        $run = Invoke-Case -Facts $lower
        $VaultTest.AzureCall.Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
        @($run.Artifact.vaults).Count | Should -Be 0
    }

    It 'reads nothing for a Recovery Services vault or for a vault with a known state' {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case 'backup-guard-false')
        [void](Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.state' = 'Unknown' }))
        [void](Invoke-Case -Facts (New-VaultSecurityFacts -Name 'facts-backup-vault-synthetic.json'))
        [void](Invoke-Case -Facts (New-VaultSecurityFacts -Name 'facts-backup-vault-synthetic.json' -Change @{ 'resourceGuard.state' = 'None' }))
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'makes no call that is not a GET: every recorded call of every case above is a GET' {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case 'backup-guard-true')
        [void](Invoke-Case -Facts (New-DeniedBackupVault))
        Use-GuardAnswer -Answer (New-VaultSecurityFailure -Kind 'denied')
        [void](Invoke-Case -Facts (New-DeniedBackupVault))
        $VaultTest.AzureCall.Count | Should -Be 2
        @($VaultTest.AzureCall | Where-Object { $_.Method -cne 'GET' -or $_.Kind -cne 'rest' }).Count | Should -Be 0
    }
}

Describe 'vault-resource-guard: the cut of maxFindings keeps the most severe finding' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'keeps the high finding of the last vault when maxFindings cuts to one, and the artifact holds every finding in the order of the report: severity first' {
        $facts = New-VaultSecurityFacts -Count 3
        Set-VaultFact -Vault $facts.vaults[0] -Path 'resourceGuard.state' -Value 'Enabled'
        Set-VaultFact -Vault $facts.vaults[0] -Path 'resourceGuard.isolation' -Value 'same-subscription'
        Set-VaultFact -Vault $facts.vaults[1] -Path 'resourceGuard.state' -Value 'Enabled'
        Set-VaultFact -Vault $facts.vaults[1] -Path 'resourceGuard.isolation' -Value 'different-subscription'
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].severity | Should -BeExactly 'high'
        $run.Result.findings[0].resourceRef | Should -Match '/vaults/rsv-fixture-03\z'
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('high rsv-fixture-03', 'medium rsv-fixture-01')
        $run.Result.coverage.reason | Should -BeExactly 'vault-limit'
    }

    It 'breaks a tie of severity by the check id: the association finding of the second vault comes before the isolation finding of the first' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-resource-guard.association' = @{ severity = 'medium' } }
        $facts = New-VaultSecurityFacts -Count 2
        Set-VaultFact -Vault $facts.vaults[0] -Path 'resourceGuard.state' -Value 'Enabled'
        Set-VaultFact -Vault $facts.vaults[0] -Path 'resourceGuard.isolation' -Value 'same-subscription'
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.id }) | Should -BeExactly @('medium vault-resource-guard.association', 'medium vault-resource-guard.isolation')
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].id | Should -BeExactly 'vault-resource-guard.association'
    }

    It 'breaks a tie of severity and check id by the vault id and not by the order in which the facts list the vaults' {
        $facts = New-VaultSecurityFacts -Count 3
        $facts.vaults = @($facts.vaults[2], $facts.vaults[0], $facts.vaults[1])
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 2 }
        @($run.Artifact.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02', 'rsv-fixture-03')
        @($run.Result.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02')
    }
}

Describe 'vault-resource-guard: the wiring of the skeleton (the skeleton itself is tested in VaultImmutability.Tests.ps1)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'returns one valid native result with the module id, the stage, the class and the pointer to its artifact' {
        $run = Invoke-Case
        $run.Count | Should -Be 1
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $run.Result.stage | Should -BeExactly 'protect'
        $run.Result.module.id | Should -BeExactly 'vault-resource-guard'
        $run.Result.module.class | Should -BeExactly 'protection-posture'
        $run.Result.coverage.scope.unit | Should -BeExactly 'vaults'
        $run.Result.evidence.artifactPath | Should -BeExactly 'posture/vault-resource-guard.json'
    }

    It 'writes the artifact, and only the artifact, with the owned fact of the vault' {
        $run = Invoke-Case
        $run.File.Count | Should -Be 1
        $run.File[0] | Should -BeExactly 'posture/vault-resource-guard.json'
        $run.Artifact.moduleId | Should -BeExactly 'vault-resource-guard'
        ($run.Artifact.vaults[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,type,resourceGuard'
        $run.Artifact.vaults[0].resourceGuard.state | Should -BeExactly 'None'
        @($run.Artifact.findings).Count | Should -Be 1
    }

    It 'writes the members of the fact that the closed artifact schema lists (state and isolation), and not a member that the facts library may add' {
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.futureMember' = 'x' })
        $run.Artifact.vaults[0].resourceGuard.state | Should -BeExactly 'None'
        ($run.Artifact.vaults[0].resourceGuard.PSObject.Properties.Name -join ',') | Should -BeExactly 'state,isolation'
    }

    It 'writes nothing under -WhatIf and still returns the result' {
        $run = Invoke-Case -PassWhatIf
        $run.File.Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'gives not-applicable(provider-not-azure-backup) before any read for a manifest that names another provider' {
        $run = Invoke-Case -Manifest (New-VaultSecurityManifest -Provider 'mars')
        $run.Result.coverage.state | Should -BeExactly 'not-applicable'
        $run.Result.coverage.reason | Should -BeExactly 'provider-not-azure-backup'
        $VaultTest.FactsCall.Count | Should -Be 0
    }

    It 'gives unavailable(customer-config) for an option that cannot be used, and unavailable(baseline-invalid) for a baseline that cannot be read' {
        (Invoke-Case -Option @{ maxVaults = 0 }).Result.coverage.reason | Should -BeExactly 'customer-config'
        $VaultTest.BaselineError = [System.InvalidOperationException]::new('the baseline is invalid')
        (Invoke-Case).Result.coverage.reason | Should -BeExactly 'baseline-invalid'
    }

    It 'passes the coverage of the facts on: unavailable(rbac) and partial(vault-limit) with the skipped vaults counted' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Coverage ([pscustomobject]@{ state = 'unavailable'; reason = 'rbac' }))
        $run.Result.coverage.state | Should -BeExactly 'unavailable'
        $run.Result.coverage.reason | Should -BeExactly 'rbac'
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Count 3) -Option @{ maxVaults = 2 }
        $run.Result.coverage.reason | Should -BeExactly 'vault-limit'
        $run.Result.coverage.scope.skipped | Should -Be 1
    }

    It 'lowers the finding that an override covers to info and writes the applied override to the artifact' {
        $override = [pscustomobject]@{ checkId = 'vault-resource-guard.association'; vaultId = '*'; reason = 'accepted'; approvedBy = 'owner'; approvedAtUtc = '2026-11-01T00:00:00Z'; expiresUtc = '2026-12-01T00:00:00Z' }
        $run = Invoke-Case -Option @{ overrides = @($override) }
        (Get-Finding -Run $run -Check 'vault-resource-guard.association')[0].severity | Should -BeExactly 'info'
        @($run.Artifact.overrides).Count | Should -Be 1
    }

    It 'answers the preflight with one ok row when a vault is found, and not ok with a remediation when none is' {
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows.Count | Should -Be 1
        $rows[0].ok | Should -BeTrue
        $VaultTest.FactsAnswer = New-VaultSecurityFailure -Kind 'denied'
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows[0].ok | Should -BeFalse
        $rows[0].id | Should -BeExactly 'no-vaults-found'
        $rows[0].remediation.Length | Should -BeGreaterThan 0
    }

    It 'reads nothing beyond the facts during the preflight, not even for a Backup vault whose proxies could not be read' {
        $VaultTest.FactsAnswer = New-DeniedBackupVault
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows[0].ok | Should -BeTrue
        $VaultTest.AzureCall.Count | Should -Be 0
    }
}

Describe 'vault-resource-guard: the reason of the coverage of the facts is one that Get-VaultFacts writes' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It '<Case>' -ForEach $script:FactsReasonCase {
        $coverage = [ordered]@{ state = $CoverageState }
        if ($null -ne $Word) { $coverage['reason'] = $Word }
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Coverage ([pscustomobject]$coverage))
        $run.Result.coverage.state | Should -BeExactly $CoverageState -Because 'a coverage that is not complete never becomes complete'
        $run.Result.coverage.reason | Should -BeExactly $Expect
        if ($CoverageState -ceq 'unavailable') { @($run.Result.findings).Count | Should -Be 0 }
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }
}

Describe 'vault-resource-guard: the words of the facts are read as they are written' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'does not read a read error written <Case> as the word of the facts: the vault is failed with engine-error' -ForEach $script:ReadErrorWordCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $run.Result.coverage.scope.timedOut | Should -Be 0
    }

    It 'gives the first of timeout, rbac, engine-error and vault-limit that the facts or a vault holds: <Case>' -ForEach $script:FactsVersusVaultCase {
        $coverage = [pscustomobject]@{ state = 'partial'; reason = $FactsReason }
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Coverage $coverage -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
    }
}

Describe 'vault-resource-guard: the type of a vault is one of the two documented types' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It '<Case>, and the artifact holds the vault only when its type is documented' -ForEach $script:VaultTypeCase {
        $facts = New-VaultSecurityFacts -Name $Fixture
        if ('<missing>' -ceq $TypeWord) { Set-VaultMember -Vault $facts.vaults[0] -Name 'type' -Remove }
        else { Set-VaultMember -Vault $facts.vaults[0] -Name 'type' -Value $TypeWord }
        $run = Invoke-Case -Facts $facts
        if ($Judged) {
            $run.Result.coverage.state | Should -BeExactly 'complete'
            $run.Result.coverage.scope.inspected | Should -Be 1
            @($run.Artifact.vaults).Count | Should -Be 1
        }
        else {
            $run.Result.coverage.state | Should -BeExactly 'partial'
            $run.Result.coverage.reason | Should -BeExactly 'engine-error'
            $run.Result.coverage.scope.failed | Should -Be 1
            $run.Result.coverage.scope.inspected | Should -Be 0
            @($run.Result.findings).Count | Should -Be 0 -Because 'no finding is made from the facts of a vault whose type is not a documented one'
            @($run.Artifact.vaults).Count | Should -Be 0 -Because 'the artifact lists the two vault types and is closed'
        }
        $VaultTest.AzureCall.Count | Should -Be 0
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'fails the vault of an unknown type and judges the next one: the artifact holds only that vault' {
        $facts = New-VaultSecurityFacts -Count 2
        Set-VaultMember -Vault $facts.vaults[0] -Name 'type' -Value 'Foo'
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.total | Should -Be 2
        $run.Result.coverage.scope.inspected | Should -Be 1
        $run.Result.coverage.scope.failed | Should -Be 1
        @($run.Result.findings | Where-Object { $_.resourceRef -cmatch '-01\z' }).Count | Should -Be 0
        @($run.Artifact.vaults).Count | Should -Be 1
        $run.Artifact.vaults[0].id | Should -Match '-02\z'
    }

    It 'keeps the more important failure of a vault of an unknown type that has a read error: <Case>' -ForEach @(
        @{ Case = 'a denied read'; Entry = @('rbac'); Reason = 'rbac'; Failed = 1; TimedOut = 0 }
        @{ Case = 'a timeout'; Entry = @('timeout'); Reason = 'timeout'; Failed = 0; TimedOut = 1 }
        @{ Case = 'a read error that no word names'; Entry = @('boom'); Reason = 'engine-error'; Failed = 1; TimedOut = 0 }
    ) {
        $facts = New-VaultSecurityFacts -ReadError $Entry
        Set-VaultMember -Vault $facts.vaults[0] -Name 'type' -Value 'Foo'
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed | Should -Be $Failed
        $run.Result.coverage.scope.timedOut | Should -Be $TimedOut
        @($run.Result.findings).Count | Should -Be 0
        @($run.Artifact.vaults).Count | Should -Be 0
    }
}

Describe 'vault-resource-guard: the artifact writes a documented word for each member of the fact' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It '<Case>, the artifact is valid under the real schema, and the vault is judged accordingly' -ForEach $script:ArtifactMemberCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change $Change -Remove $Remove)
        $fact = $run.Artifact.vaults[0].resourceGuard
        $fact.PSObject.Properties.Name | Should -Contain $Member
        $fact.$Member | Should -BeExactly $Written
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
        $run.Result.coverage.scope.failed | Should -Be $Failed
        if ($Failed -eq 1) {
            $run.Result.coverage.state | Should -BeExactly 'partial'
            $run.Result.coverage.reason | Should -BeExactly 'engine-error'
            $run.Result.coverage.scope.inspected | Should -Be 0
        }
        else { $run.Result.coverage.state | Should -BeExactly 'complete' }
    }

    It 'leaves a fact that is <Case> out of the artifact, fails the vault, and the artifact stays valid' -ForEach @(
        @{ Case = 'a text'; Value = 'Foo' }
        @{ Case = 'a number'; Value = 5 }
        @{ Case = 'a boolean'; Value = $true }
    ) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'resourceGuard' = $Value })
        $run.Artifact.vaults[0].PSObject.Properties.Name | Should -Not -Contain 'resourceGuard'
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'writes the documented words of the guard that it read from the vault property, and the artifact is valid: <Answer>' -ForEach @(
        @{ Answer = 'backup-guard-true'; State = 'Enabled' }
        @{ Answer = 'backup-guard-false'; State = 'None' }
    ) {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case $Answer)
        $run = Invoke-Case -Facts (New-DeniedBackupVault -ReadError @())
        $run.Artifact.vaults[0].resourceGuard.state | Should -BeExactly $State
        $run.Artifact.vaults[0].resourceGuard.isolation | Should -BeExactly 'unknown'
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'holds the words of the real schema for the resourceGuard fact: the documented values of these rows are the schema''s' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'))) -Depth 30
        $fact = $schema.'$defs'.resourceGuard
        ($fact.properties.state.enum -join ',') | Should -BeExactly 'Enabled,None,Unknown'
        ($fact.properties.isolation.enum -join ',') | Should -BeExactly 'same-subscription,different-subscription,different-tenant-inferred,unknown'
        (@($fact.required) -join ',') | Should -BeExactly 'state,isolation'
    }
}

Describe 'vault-resource-guard: the detail of a finding fits the 80 characters that the title keeps' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    # New-PostureFinding cuts a detail of more than 80 characters in the middle of a word. The detail of the association finding is the state, with the note of the read of the vault property
    # when the state came from there, and the evidence marker of the fact joins it only while the whole detail still fits: with the documented marker (absent) the longest detail is 66
    # characters. The detail of the isolation finding is one word of at most 17 characters.
    It 'adds the evidence marker of the fact to the detail only while the whole detail fits in 80 characters: <Case>' -ForEach @(
        @{ Case = 'a marker that brings the detail to exactly 80 characters'; Marker = ('e' * 59); Carried = $true }
        @{ Case = 'a marker that brings the detail to 81 characters'; Marker = ('e' * 60); Carried = $false }
        @{ Case = 'the documented marker absent'; Marker = 'absent'; Carried = $true }
    ) {
        $run = Invoke-Case -Facts (New-Guard -Change @{ 'resourceGuard.evidence' = $Marker })
        $expected = $(if ($Carried) { "state None; evidence $Marker" } else { 'state None' })
        $VaultTest.FindingCall[0].Detail | Should -BeExactly $expected
        $VaultTest.FindingCall[0].Detail.Length | Should -BeLessOrEqual 80
        (Get-Finding -Run $run -Check 'vault-resource-guard.association')[0].title | Should -Match ([regex]::Escape("($expected)") + '\z')
    }

    It 'does the same when the state came from the vault property, whose note takes 38 characters: <Case>' -ForEach @(
        @{ Case = 'a marker that brings the detail to exactly 80 characters'; Marker = ('e' * 20); Carried = $true }
        @{ Case = 'a marker that brings the detail to 81 characters'; Marker = ('e' * 21); Carried = $false }
        @{ Case = 'the documented marker absent'; Marker = 'absent'; Carried = $true }
    ) {
        Use-GuardAnswer -Answer (Get-VaultSecurityAnswer -Group 'vaultProperties' -Case 'backup-guard-false')
        $facts = New-DeniedBackupVault -ReadError @()
        Set-VaultFact -Vault $facts.vaults[0] -Path 'resourceGuard.evidence' -Value $Marker
        $run = Invoke-Case -Facts $facts
        $base = 'state None (from isVaultProtectedByResourceGuard)'
        $expected = $(if ($Carried) { "$base; evidence $Marker" } else { $base })
        $VaultTest.FindingCall[0].Detail | Should -BeExactly $expected
        $VaultTest.FindingCall[0].Detail.Length | Should -BeLessOrEqual 80
        (Get-Finding -Run $run -Check 'vault-resource-guard.association')[0].title | Should -Match ([regex]::Escape("($expected)") + '\z')
    }
}

Describe 'vault-resource-guard: the real libraries (the real answer of Get-VaultFacts, the real findings, the real artifact schema)' {

    BeforeAll {
        $script:RealFacts = New-VaultSecurityRealFacts
        $script:RealDenied = New-VaultSecurityRealFacts -DenyProxy
        $script:RealSame = New-VaultSecurityRealFacts -Proxy @{ value = @(@{ properties = @{ resourceGuardResourceId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-guard/providers/Microsoft.DataProtection/resourceGuards/guard-1' } }) }
        $script:RealNoVault = New-VaultSecurityRealFacts -NoVault
    }

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'compares the registry as data with the shipped baseline for the checks of this module' {
        @(Get-VaultSecurityRegistryDifference -Check 'vault-resource-guard.association', 'vault-resource-guard.isolation') | Should -BeNullOrEmpty
    }

    It 'reads the real answer of two vaults with no guard: one association finding of high for each, and a complete read' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealFacts)
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 2
        $finding = Get-Finding -Run $run -Check 'vault-resource-guard.association'
        $finding.Count | Should -Be 2
        @($finding | Where-Object { $_.severity -cne 'high' }).Count | Should -Be 0
        $finding[0].title | Should -Match '\(state None\)\z'
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'reads the real answer of a guard in the subscription of the vault: the finding of the isolation is medium, with the word of the variant in the title' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealSame)
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $finding = Get-Finding -Run $run -Check 'vault-resource-guard.isolation'
        $finding.Count | Should -Be 2
        @($finding | Where-Object { $_.severity -cne 'medium' }).Count | Should -Be 0
        $finding[0].title | Should -Match '\(same-subscription\)\z'
        (Get-Finding -Run $run -Check 'vault-resource-guard.association').Count | Should -Be 0
    }

    It 'takes the real answer of a denied proxy list as it is: the library already read the state from the vault property, so the module makes no read of its own, and the vault is failed with the reason rbac' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealDenied)
        $VaultTest.AzureCall.Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'rbac'
        $run.Result.coverage.scope.failed | Should -Be 2
        (Get-Finding -Run $run -Check 'vault-resource-guard.association').Count | Should -Be 2
    }

    It 'writes an artifact that the real schema accepts: <Case>' -ForEach @(
        @{ Case = 'a complete result'; Kind = 'complete' }
        @{ Case = 'a partial result (the real answer of a denied proxy list)'; Kind = 'partial' }
        @{ Case = 'an unavailable result (no vault in the subscription)'; Kind = 'unavailable' }
    ) {
        $answer = Copy-VaultSecurityValue -Value $(switch ($Kind) { 'partial' { $script:RealDenied } 'unavailable' { $script:RealNoVault } default { $script:RealFacts } })
        $run = Invoke-Case -Facts $answer
        $run.Result.coverage.state | Should -BeExactly $Kind
        $run.File | Should -Contain 'posture/vault-resource-guard.json'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'holds no vault name, location, subscription, tenant or guard address in the artifact: the id and the type of a vault and the fact that the module owns, and a link to the documentation only' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealSame)
        foreach ($entry in $run.Artifact.vaults) { ($entry.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,type,resourceGuard' }
        $run.ArtifactText | Should -Not -Match '(?i)"(name|location|subscriptionId|tenantId|resourceGuardResourceId)"'
        $run.ArtifactText | Should -Not -Match '(?i)resourceGuards/'
        $run.ArtifactText | Should -Not -Match 'https?://(?!learn\.microsoft\.com/)'
    }
}
