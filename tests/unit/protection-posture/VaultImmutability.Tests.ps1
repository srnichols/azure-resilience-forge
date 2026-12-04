#Requires -Version 7.4
#Requires -Modules Pester

# the vault-immutability module (src/scripts/dr-pipeline/stage-modules/protect/vault-immutability.ps1) and, because the block between the skeleton
# markers is the same text in the five vault security modules, the shared skeleton: the provider rule, the options, the coverage, the overrides, the artifact and
# -Preflight. The skeleton is tested here once and in depth (the last Describe of VaultImmutability.Tests.ps1 compares the copies byte for byte); the other four files test
# their own matrix and the wiring of their module (its id, its artifact, its checks).
# The matrix of the check registry is data below and every row is a test. Get-VaultFacts and Resolve-PostureOverride are doubles that keep the contract of PIF-1 and PIF-4
# (tests/protection-posture/fixtures/vault-security/VaultSecurityTestKit.ps1); New-PostureFinding is the REAL function (the kit records the call and forwards it), the baseline is
# the shipped one as the real reader returns it, and one block at the end reads the real answer of Get-VaultFacts and validates the artifacts against the real schema.
# What it guards: the state check (Disabled and Unlocked take the severity of their variant in the baseline, Unlocked is capped at medium, Locked gives nothing); the duration
# check, and the info note of a Locked or Unlocked vault whose period was not compared because the facts give no configuration; the order of the findings before the cut of
# maxFindings (severity, check id, vault id); an unknown value, a read error and a denied read are never a pass (scope.failed, coverage partial), and a vault with several failures gets the reason timeout, then
# rbac, then engine-error; no Azure call is made; a check that the baseline does not list is not evaluated; the provider rule; the options; the coverage of the facts; the
# baseline error; the overrides; the artifact (its members are those of the closed schema); -WhatIf; -Preflight; and the import of the real libraries when no posture function
# is defined.

BeforeDiscovery {
    # The value-to-severity matrix of the check registry for vault-immutability.state (the severity that the shipped baseline carries for Disabled is high).
    $script:StateCase = @(
        @{ Value = 'Disabled'; Severity = 'high' }
        @{ Value = 'Unlocked'; Severity = 'medium' }
        @{ Value = 'Locked'; Severity = 'none' }
    )
    # vault-immutability.duration: a time-based period shorter than the longest backup policy retention is medium; an equal or a longer one is nothing.
    $script:DurationCase = @(
        @{ Case = 'one day shorter'; Duration = 34; Longest = 35; Severity = 'medium' }
        @{ Case = 'much shorter'; Duration = 7; Longest = 365; Severity = 'medium' }
        @{ Case = 'equal'; Duration = 35; Longest = 35; Severity = 'none' }
        @{ Case = 'one day longer'; Duration = 36; Longest = 35; Severity = 'none' }
    )
    # A value that is none of the three states is never a pass: the vault is counted in scope.failed.
    $script:UnknownCase = @(
        @{ Case = 'Unknown'; Value = 'Unknown' }
        @{ Case = 'an unlisted word'; Value = 'Locked-ish' }
        @{ Case = 'the right word in another letter case'; Value = 'locked' }
        @{ Case = 'a word with a zero-width space'; Value = ('Locked' + [char]0x200B) }
        @{ Case = 'a word with a soft hyphen'; Value = ('Unlocked' + [char]0x00AD) }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'a number'; Value = 5 }
    )
    $script:ProviderCase = @(
        @{ Case = 'mars'; Provider = 'mars'; Partner = '' }
        @{ Case = 'mabs'; Provider = 'mabs'; Partner = '' }
        @{ Case = 'azure-site-recovery'; Provider = 'azure-site-recovery'; Partner = '' }
        @{ Case = 'a partner id'; Provider = 'partner:contoso-backup'; Partner = '' }
        @{ Case = 'azure-backup in another letter case'; Provider = 'Azure-Backup'; Partner = '' }
        @{ Case = 'azure-backup with a zero-width space'; Provider = ('azure-backup' + [char]0x200B); Partner = '' }
        @{ Case = 'the deprecated backupPartner alone'; Provider = ''; Partner = 'contoso-backup' }
    )
    $script:OptionCase = @(
        @{ Case = 'maxVaults 0'; Name = 'maxVaults'; Value = 0 }
        @{ Case = 'maxVaults 101'; Name = 'maxVaults'; Value = 101 }
        @{ Case = 'maxVaults 2.5'; Name = 'maxVaults'; Value = 2.5 }
        @{ Case = 'maxVaults as text'; Name = 'maxVaults'; Value = '5' }
        @{ Case = 'maxVaults as a boolean'; Name = 'maxVaults'; Value = $true }
        @{ Case = 'maxFindings 0'; Name = 'maxFindings'; Value = 0 }
        @{ Case = 'maxFindings 1001'; Name = 'maxFindings'; Value = 1001 }
        @{ Case = 'vaultIds as a text'; Name = 'vaultIds'; Value = 'not-a-list' }
        @{ Case = 'vaultIds with a blank item'; Name = 'vaultIds'; Value = @('/subscriptions/x', ' ') }
        @{ Case = 'vaultIds with a number'; Name = 'vaultIds'; Value = @(1) }
        @{ Case = 'overrides as an object'; Name = 'overrides'; Value = @{ checkId = 'x' } }
        @{ Case = 'overrides with a text item'; Name = 'overrides'; Value = @('x') }
    )
    $script:ReadErrorCase = @(
        @{ Case = 'a denied read as a text'; Entry = @('rbac'); Reason = 'rbac' }
        @{ Case = 'a denied read as an object with a reason'; Entry = @([pscustomobject]@{ reason = 'rbac' }); Reason = 'rbac' }
        @{ Case = 'a timeout'; Entry = @('timeout'); Reason = 'timeout' }
        @{ Case = 'a read error that no word names'; Entry = @('boom'); Reason = 'engine-error' }
        @{ Case = 'an error and a denied read (rbac wins)'; Entry = @('boom', 'rbac'); Reason = 'rbac' }
        @{ Case = 'a timeout and an error (timeout wins)'; Entry = @('boom', 'timeout'); Reason = 'timeout' }
        @{ Case = 'a timeout and a denied read (timeout wins)'; Entry = @('timeout', 'rbac'); Reason = 'timeout' }
        @{ Case = 'a denied read and a timeout (timeout wins)'; Entry = @('rbac', 'timeout'); Reason = 'timeout' }
        @{ Case = 'an error, a denied read and a timeout (timeout wins)'; Entry = @('boom', 'rbac', 'timeout'); Reason = 'timeout' }
    )
    $script:FactsCoverageCase = @(
        @{ Case = 'unavailable with a reason'; Coverage = @{ state = 'unavailable'; reason = 'no-vaults-found' }; State = 'unavailable'; Reason = 'no-vaults-found' }
        @{ Case = 'unavailable with a denied read'; Coverage = @{ state = 'unavailable'; reason = 'rbac' }; State = 'unavailable'; Reason = 'rbac' }
        @{ Case = 'unavailable with a reason that is no token'; Coverage = @{ state = 'unavailable'; reason = 'No Token' }; State = 'unavailable'; Reason = 'engine-error' }
        @{ Case = 'unavailable with no reason'; Coverage = @{ state = 'unavailable' }; State = 'unavailable'; Reason = 'engine-error' }
        @{ Case = 'not-applicable'; Coverage = @{ state = 'not-applicable'; reason = 'x' }; State = 'unavailable'; Reason = 'engine-error' }
        @{ Case = 'a state in another letter case'; Coverage = @{ state = 'Complete' }; State = 'unavailable'; Reason = 'engine-error' }
        @{ Case = 'partial with a denied read'; Coverage = @{ state = 'partial'; reason = 'rbac' }; State = 'partial'; Reason = 'rbac' }
        @{ Case = 'partial with the vault limit'; Coverage = @{ state = 'partial'; reason = 'vault-limit'; scope = @{ skipped = 4 } }; State = 'partial'; Reason = 'vault-limit' }
    )
    $script:ThrowCase = @(
        @{ Case = 'a denied read'; Kind = 'denied'; Reason = 'rbac' }
        @{ Case = 'an unauthorized read'; Kind = 'unauthorized'; Reason = 'rbac' }
        @{ Case = 'a server error'; Kind = 'server-error'; Reason = 'engine-error' }
        @{ Case = 'the deadline'; Kind = 'deadline'; Reason = 'timeout' }
        @{ Case = 'a plain error'; Kind = 'plain'; Reason = 'engine-error' }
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
    # The artifact is closed (posture-module-artifact.schema.json), and every member of the immutability fact is one of its documented values or its documented unknown, whatever the facts library
    # says: the word Unknown for the state, a null for the configuration and the two numbers of days, and no evidence member (it has no unknown, so it is left out). A value that is not documented
    # (another letter case, a text that is no word, an empty text, a number or a boolean where a word is, a fraction, a negative number, a text or a boolean where a whole number of days is) is
    # replaced, and the vault is a failed unit, partial(engine-error), as an Unknown word is. A member that is null or missing is the
    # unknown that the schema allows for the configuration and the two numbers, and no evidence for the evidence: no complaint; for the state it is no word. Written is what the artifact holds
    # at the member: a value, $null (the member is there and null) or '<omitted>' (the member is not written); Failed is 1 when the vault is a failed unit.
    $wrongWord = @(
        @{ Label = "'Foo'"; Value = 'Foo' }
        @{ Label = 'an empty text'; Value = '' }
        @{ Label = 'a number'; Value = 5 }
        @{ Label = 'a boolean'; Value = $true }
    )
    $wrongCount = @(
        @{ Label = 'a fraction (7.5)'; Value = 7.5 }
        @{ Label = 'a negative number (-1)'; Value = -1 }
        @{ Label = "a text ('x')"; Value = 'x' }
        @{ Label = "a number that is written as a text ('14')"; Value = '14' }
        @{ Label = 'a boolean'; Value = $true }
        @{ Label = 'a number that no long can hold (1e30)'; Value = 1e30 }
    )
    $script:ArtifactMemberCase = @(
        foreach ($word in @('Disabled', 'Unlocked', 'Locked', 'Unknown')) {
            @{ Case = "state $word is documented and is written as it is"; Member = 'state'; Change = @{ 'immutability.state' = $word }; Remove = @(); Written = $word; Failed = [int]($word -ceq 'Unknown') }
            @{ Case = "state '$($word.ToLowerInvariant())' is not the word ${word}: written Unknown"; Member = 'state'; Change = @{ 'immutability.state' = $word.ToLowerInvariant() }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        foreach ($wrong in $wrongWord + @(@{ Label = 'null'; Value = $null })) {
            @{ Case = "state $($wrong.Label) is no word: written Unknown"; Member = 'state'; Change = @{ 'immutability.state' = $wrong.Value }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        @{ Case = 'state that the fact does not carry is no word: written Unknown'; Member = 'state'; Change = @{}; Remove = @('immutability.state'); Written = 'Unknown'; Failed = 1 }
        @{ Case = 'configuration null is the unknown that the schema allows: written null'; Member = 'configuration'; Change = @{ 'immutability.configuration' = $null }; Remove = @(); Written = $null; Failed = 0 }
        @{ Case = 'configuration that the fact does not carry is null'; Member = 'configuration'; Change = @{}; Remove = @('immutability.configuration'); Written = $null; Failed = 0 }
        @{ Case = 'configuration AsPerPolicy is documented and is written as it is'; Member = 'configuration'; Change = @{ 'immutability.configuration' = 'AsPerPolicy' }; Remove = @(); Written = 'AsPerPolicy'; Failed = 0 }
        @{ Case = 'configuration TimeBased is documented and is written as it is'; Member = 'configuration'; Change = @{ 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = 60; 'immutability.longestPolicyRetentionDays' = 30 }; Remove = @(); Written = 'TimeBased'; Failed = 0 }
        foreach ($word in @('AsPerPolicy', 'TimeBased')) {
            @{ Case = "configuration '$($word.ToLowerInvariant())' is not the word ${word}: written null"; Member = 'configuration'; Change = @{ 'immutability.configuration' = $word.ToLowerInvariant() }; Remove = @(); Written = $null; Failed = 1 }
        }
        foreach ($wrong in $wrongWord) {
            @{ Case = "configuration $($wrong.Label) is no word: written null"; Member = 'configuration'; Change = @{ 'immutability.configuration' = $wrong.Value }; Remove = @(); Written = $null; Failed = 1 }
        }
        foreach ($member in @('durationInDays', 'longestPolicyRetentionDays')) {
            $path = "immutability.$member"
            @{ Case = "$member null is the unknown that the schema allows: written null"; Member = $member; Change = @{ $path = $null }; Remove = @(); Written = $null; Failed = 0 }
            @{ Case = "$member that the fact does not carry is null"; Member = $member; Change = @{}; Remove = @($path); Written = $null; Failed = 0 }
            @{ Case = "$member 0 is a whole number of at least 0 and is written as it is"; Member = $member; Change = @{ $path = 0 }; Remove = @(); Written = 0; Failed = 0 }
            @{ Case = "$member 365 is a whole number of at least 0 and is written as it is"; Member = $member; Change = @{ $path = 365 }; Remove = @(); Written = 365; Failed = 0 }
            @{ Case = "$member 365.0 (a whole number held as a double) is written as the whole number 365"; Member = $member; Change = @{ $path = 365.0 }; Remove = @(); Written = 365; Failed = 0 }
            @{ Case = "$member 9.1e18 (a whole number that a double holds above 2^53) is written as the integer 9100000000000000000"; Member = $member; Change = @{ $path = 9.1e18 }; Remove = @(); Written = 9100000000000000000; Failed = 0 }
            @{ Case = "$member 9223372036854774784 (the largest double below 2^63) is a whole number that a long holds and is written as it is"; Member = $member; Change = @{ $path = 9223372036854774784.0 }; Remove = @(); Written = 9223372036854774784; Failed = 0 }
            @{ Case = "$member 9223372036854775808 (2^63, the first number that no long holds) is no whole number that the schema holds: written null"; Member = $member; Change = @{ $path = 9223372036854775808.0 }; Remove = @(); Written = $null; Failed = 1 }
            foreach ($wrong in $wrongCount) {
                @{ Case = "$member $($wrong.Label) is no whole number of at least 0: written null"; Member = $member; Change = @{ $path = $wrong.Value }; Remove = @(); Written = $null; Failed = 1 }
            }
        }
        foreach ($word in @('read', 'absent')) {
            @{ Case = "evidence $word is documented and is written as it is"; Member = 'evidence'; Change = @{ 'immutability.evidence' = $word }; Remove = @(); Written = $word; Failed = 0 }
        }
        @{ Case = 'evidence null is no evidence: the member is left out'; Member = 'evidence'; Change = @{ 'immutability.evidence' = $null }; Remove = @(); Written = '<omitted>'; Failed = 0 }
        @{ Case = 'evidence that the fact does not carry is left out'; Member = 'evidence'; Change = @{}; Remove = @('immutability.evidence'); Written = '<omitted>'; Failed = 0 }
        foreach ($written in @('Read', 'READ', 'Absent', 'ABSENT')) {
            @{ Case = "evidence '$written' is not a documented word: the member is left out"; Member = 'evidence'; Change = @{ 'immutability.evidence' = $written }; Remove = @(); Written = '<omitted>'; Failed = 1 }
        }
        foreach ($wrong in $wrongWord) {
            @{ Case = "evidence $($wrong.Label) is not a documented word: the member is left out"; Member = 'evidence'; Change = @{ 'immutability.evidence' = $wrong.Value }; Remove = @(); Written = '<omitted>'; Failed = 1 }
        }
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
    $script:Path = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'vault-immutability.ps1'

    function Invoke-Case {
        param([AllowNull()][object]$Facts = $null, [hashtable]$Option = @{}, [AllowNull()][pscustomobject]$Manifest = $null, [switch]$PassWhatIf)
        Invoke-VaultSecurityCase -Path $script:Path -Root $TestDrive -Facts $Facts -Option $Option -Manifest $Manifest -PassWhatIf:$PassWhatIf
    }

    function Get-Finding {
        param([Parameter(Mandatory)][pscustomobject]$Run, [string]$Check = '')
        , (Get-VaultSecurityFinding -Run $Run -Check $Check)
    }
}

AfterAll {
    Uninstall-PostureStubs -State $script:StubState
    Remove-VaultSecurityOwnModule -RepoRoot $script:RepoRoot -Before $script:ModulesBefore
}

Describe 'vault-immutability: the state check (the value-to-severity matrix of the check registry)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reports a vault whose immutability is <Value> with the severity <Severity>' -ForEach $script:StateCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.state' = $Value })
        $run.Count | Should -Be 1
        $finding = Get-Finding -Run $run -Check 'vault-immutability.state'
        if ($Severity -ceq 'none') { $finding.Count | Should -Be 0 }
        else {
            $finding.Count | Should -Be 1
            $finding[0].severity | Should -BeExactly $Severity
            $finding[0].category | Should -BeExactly 'posture'
            $finding[0].resourceRef | Should -Match '/vaults/rsv-fixture-01\z'
            $finding[0].remediation.Length | Should -BeGreaterThan 0
        }
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 1
    }

    It 'reads the observed Recovery Services vault, which has no immutability setting, as not configured: the finding of Disabled, and a complete read' {
        $run = Invoke-Case
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.failed | Should -Be 0
        $finding = Get-Finding -Run $run
        $finding.Count | Should -Be 1
        $finding[0].id | Should -BeExactly 'vault-immutability.state'
        $finding[0].severity | Should -BeExactly 'high'
    }

    It 'takes the severity of Disabled from the variant of the baseline and not from a number of its own' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-immutability.state' = @{ severityByDetail = @{ Disabled = 'critical' } } }
        (Get-Finding -Run (Invoke-Case) -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'critical'
    }

    It 'takes the severity of the check for a baseline that holds no variant: Disabled is critical and Unlocked is lowered to medium' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-immutability.state' = @{ severity = 'critical'; severityByDetail = $null } }
        (Get-Finding -Run (Invoke-Case) -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'critical'
        $unlocked = New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Unlocked' }
        (Get-Finding -Run (Invoke-Case -Facts $unlocked) -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'medium'
    }

    It 'lowers Unlocked to medium when its variant says high, and never raises it above the baseline when that says low' {
        $unlocked = New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Unlocked' }
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-immutability.state' = @{ severityByDetail = @{ Unlocked = 'high' } } }
        (Get-Finding -Run (Invoke-Case -Facts $unlocked) -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'medium'
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-immutability.state' = @{ severityByDetail = @{ Unlocked = 'low' } } }
        (Get-Finding -Run (Invoke-Case -Facts $unlocked) -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'low'
    }

    It 'passes the word of the state as the detail, so that the library takes the severity of that variant: <Value>' -ForEach @(
        @{ Value = 'Disabled'; Severity = 'high' }
        @{ Value = 'Unlocked'; Severity = 'medium' }
    ) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.state' = $Value; 'immutability.evidence' = 'read' })
        $VaultTest.FindingCall[0].Detail | Should -BeExactly $Value
        $finding = Get-Finding -Run $run -Check 'vault-immutability.state'
        $finding[0].severity | Should -BeExactly $Severity
        $finding[0].title | Should -Match ('\(' + $Value + '\)\z')
    }

    It 'leaves the evidence marker of the fact in the artifact, where the report takes it from, and not in the title of the finding' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.evidence' = 'absent' })
        $VaultTest.FindingCall[0].Detail | Should -BeExactly 'Disabled'
        (Get-Finding -Run $run)[0].title | Should -Not -Match 'evidence'
        $run.Artifact.vaults[0].immutability.evidence | Should -BeExactly 'absent'
    }

    It 'makes no Azure call of its own: the facts library reads, once' {
        [void](Invoke-Case)
        $VaultTest.AzureCall.Count | Should -Be 0
        $VaultTest.FactsCall.Count | Should -Be 1
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
        Should -Invoke Invoke-ScanAzGraph -Times 0 -Exactly
    }

    It 'does not cap the finding of a Backup vault in a preview region of soft delete: the preview rule belongs to soft delete, and immutability is no preview feature (Disabled stays high)' {
        $facts = New-VaultSecurityFacts -Name 'facts-backup-vault-synthetic.json' -Change @{ 'immutability.state' = 'Disabled' }
        $facts.vaults[0].facts.softDelete.previewRegion | Should -BeTrue
        $run = Invoke-Case -Facts $facts
        $VaultTest.FindingCall[0].Preview | Should -BeFalse
        (Get-Finding -Run $run -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'high'
    }
}

Describe 'vault-immutability: the duration check' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reports a time-based period that is <Case> than the longest policy retention with the severity <Severity>' -ForEach $script:DurationCase {
        $facts = New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = $Duration; 'immutability.longestPolicyRetentionDays' = $Longest }
        $run = Invoke-Case -Facts $facts
        $finding = Get-Finding -Run $run -Check 'vault-immutability.duration'
        if ($Severity -ceq 'none') { $finding.Count | Should -Be 0 }
        else {
            $finding.Count | Should -Be 1
            $finding[0].severity | Should -BeExactly $Severity
        }
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'reports both checks for an unlocked vault with a short period, in the order of the report: the duration first, because the two are medium and the check id decides' {
        $facts = New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Unlocked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = 10; 'immutability.longestPolicyRetentionDays' = 30 }
        $run = Invoke-Case -Facts $facts
        ((Get-Finding -Run $run) | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'vault-immutability.duration,vault-immutability.state'
    }

    It 'does not compare a period that is as per policy' {
        $facts = New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'AsPerPolicy'; 'immutability.durationInDays' = 1; 'immutability.longestPolicyRetentionDays' = 365 }
        (Get-Finding -Run (Invoke-Case -Facts $facts)).Count | Should -Be 0
    }

    # The configuration of the immutability period is one of the words AsPerPolicy and TimeBased, or null when the facts library could not read it (it is always null today). Another letter case, a
    # text that is no word, an empty text and a number are Unknown, so the vault is failed and the period is not compared; only the word TimeBased compares a period. A period that
    # is not compared because the configuration is null is said once, with the info note of a Locked vault; one that is not compared because the configuration is not understood is not.
    It 'compares no period whose configuration is <Case>, and fails the vault unless the configuration is a documented value' -ForEach @(
        @{ Case = 'AsPerPolicy'; Word = 'AsPerPolicy'; Failed = 0; Note = 0 }
        @{ Case = 'null'; Word = $null; Failed = 0; Note = 1 }
        @{ Case = 'TimeBased in another letter case'; Word = 'timebased'; Failed = 1; Note = 0 }
        @{ Case = 'AsPerPolicy in another letter case'; Word = 'asperpolicy'; Failed = 1; Note = 0 }
        @{ Case = 'TimeBased followed by a space'; Word = 'TimeBased '; Failed = 1; Note = 0 }
        @{ Case = 'TimeBased followed by a zero-width space'; Word = ('TimeBased' + [char]0x200B); Failed = 1; Note = 0 }
        @{ Case = 'a word that is none of them'; Word = 'Foo'; Failed = 1; Note = 0 }
        @{ Case = 'an empty text'; Word = ''; Failed = 1; Note = 0 }
        @{ Case = 'a number'; Word = 5; Failed = 1; Note = 0 }
    ) {
        $facts = New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = $Word; 'immutability.durationInDays' = 1; 'immutability.longestPolicyRetentionDays' = 365 }
        $run = Invoke-Case -Facts $facts
        (Get-Finding -Run $run -Check 'vault-immutability.duration').Count | Should -Be $Note
        if ($Failed -eq 0) {
            $run.Result.coverage.state | Should -BeExactly 'complete'
            $run.Result.coverage.scope.inspected | Should -Be 1
        }
        else {
            $run.Result.coverage.state | Should -BeExactly 'partial'
            $run.Result.coverage.reason | Should -BeExactly 'engine-error'
            $run.Result.coverage.scope.failed | Should -Be 1
            $run.Result.coverage.scope.inspected | Should -Be 0
        }
    }

    It 'keeps the finding of the state of a vault whose configuration is not understood, and fails the vault' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Disabled'; 'immutability.configuration' = 'timebased' })
        (Get-Finding -Run $run -Check 'vault-immutability.state').Count | Should -Be 1
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'does not pass a time-based period that it cannot compare: <Case>' -ForEach @(
        @{ Case = 'no longest retention'; Member = 'immutability.longestPolicyRetentionDays'; Replace = [System.DBNull]::Value }
        @{ Case = 'no duration'; Member = 'immutability.durationInDays'; Replace = [System.DBNull]::Value }
        @{ Case = 'a duration as a text'; Member = 'immutability.durationInDays'; Replace = '30' }
    ) {
        $base = @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = 30; 'immutability.longestPolicyRetentionDays' = 35 }
        $base[$Member] = $(if ($Replace -is [System.DBNull]) { $null } else { $Replace })
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change $base)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run -Check 'vault-immutability.duration').Count | Should -Be 0
    }

    It 'does not evaluate a check that the baseline does not list: <Missing>' -ForEach @(
        @{ Missing = 'vault-immutability.duration'; Change = @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = 10; 'immutability.longestPolicyRetentionDays' = 30 } }
        @{ Missing = 'vault-immutability.state'; Change = @{ 'immutability.state' = 'Disabled' } }
    ) {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @($Missing)
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change $Change)
        (Get-Finding -Run $run -Check $Missing).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'reads a baseline whose checks are held in an object as it reads one that holds them in a dictionary' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -AsObject
        (Get-Finding -Run (Invoke-Case) -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'high'
    }
}

Describe 'vault-immutability: the note of a period that was not compared' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'gives one info finding of the duration check, with the detail not-evaluated, for a <State> vault whose configuration is null, and the read stays complete' -ForEach @(
        @{ State = 'Locked'; Order = @('vault-immutability.duration') }
        @{ State = 'Unlocked'; Order = @('vault-immutability.state', 'vault-immutability.duration') }
    ) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.state' = $State })
        $note = Get-Finding -Run $run -Check 'vault-immutability.duration'
        $note.Count | Should -Be 1
        $note[0].severity | Should -BeExactly 'info'
        $note[0].category | Should -BeExactly 'posture'
        $note[0].resourceRef | Should -Match '/vaults/rsv-fixture-01\z'
        $note[0].title | Should -Match '\(not-evaluated\)\z'
        $note[0].remediation.Length | Should -BeGreaterThan 0
        @($VaultTest.FindingCall | Where-Object { $_.Check -ceq 'vault-immutability.duration' }).Detail | Should -BeExactly 'not-evaluated'
        @((Get-Finding -Run $run) | ForEach-Object { $_.id }) | Should -BeExactly $Order
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.failed | Should -Be 0
    }

    It 'gives no note for a vault whose state is <Case>: nobody compares the period of a Disabled vault, and a state that is not understood fails the vault' -ForEach @(
        @{ Case = 'Disabled'; Value = 'Disabled' }
        @{ Case = 'Unknown'; Value = 'Unknown' }
        @{ Case = 'Locked in another letter case'; Value = 'locked' }
        @{ Case = 'a word that is none of them'; Value = 'Foo' }
        @{ Case = 'Locked followed by a zero-width space'; Value = ('Locked' + [char]0x200B) }
    ) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.state' = $Value })
        (Get-Finding -Run $run -Check 'vault-immutability.duration').Count | Should -Be 0
    }

    It 'takes the severity of the note from the variant of the baseline and from nothing else: a variant of low gives low, and a baseline without the variant gives the severity of the check' {
        $locked = New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Locked' }
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-immutability.duration' = @{ severityByDetail = @{ 'not-evaluated' = 'low' } } }
        (Get-Finding -Run (Invoke-Case -Facts $locked) -Check 'vault-immutability.duration')[0].severity | Should -BeExactly 'low'
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-immutability.duration' = @{ severityByDetail = $null } }
        (Get-Finding -Run (Invoke-Case -Facts $locked) -Check 'vault-immutability.duration')[0].severity | Should -BeExactly 'medium'
    }

    It 'gives no note when the baseline does not list the duration check' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-immutability.duration')
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Locked' })
        @($run.Result.findings).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'gives one note to each Locked or Unlocked vault and none to a Disabled one, in the order of the report' {
        $facts = New-VaultSecurityFacts -Count 3 -Change @{ 'immutability.state' = 'Locked' }
        Set-VaultFact -Vault $facts.vaults[1] -Path 'immutability.state' -Value 'Unlocked'
        Set-VaultFact -Vault $facts.vaults[2] -Path 'immutability.state' -Value 'Disabled'
        $run = Invoke-Case -Facts $facts
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.id + ' ' + $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @(
            'high vault-immutability.state rsv-fixture-03'
            'medium vault-immutability.state rsv-fixture-02'
            'info vault-immutability.duration rsv-fixture-01'
            'info vault-immutability.duration rsv-fixture-02'
        )
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'does not let the notes of Locked vaults push the high finding of the last vault out of the cut of maxFindings' {
        $facts = New-VaultSecurityFacts -Count 4 -Change @{ 'immutability.state' = 'Locked' }
        Set-VaultFact -Vault $facts.vaults[3] -Path 'immutability.state' -Value 'Disabled'
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 2 }
        @($run.Result.findings | ForEach-Object { $_.severity + ' ' + $_.id + ' ' + $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @(
            'high vault-immutability.state rsv-fixture-04'
            'info vault-immutability.duration rsv-fixture-01'
        )
        @($run.Artifact.findings).Count | Should -Be 4
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'vault-limit'
    }

    It 'gives the note of a vault that carries a read error as well: the state was read, and the failure of the vault stays' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Locked' } -ReadError @('rbac'))
        (Get-Finding -Run $run -Check 'vault-immutability.duration').Count | Should -Be 1
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'rbac'
        $run.Result.coverage.scope.failed | Should -Be 1
    }
}

Describe 'vault-immutability: the cut of maxFindings keeps the most severe finding' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'keeps the high finding of the last vault when maxFindings cuts to one, and the artifact holds every finding in the order of the report: severity first' {
        $facts = New-VaultSecurityFacts -Count 3 -Change @{ 'immutability.state' = 'Unlocked'; 'immutability.configuration' = 'AsPerPolicy' }
        Set-VaultFact -Vault $facts.vaults[1] -Path 'immutability.state' -Value 'Locked'
        Set-VaultFact -Vault $facts.vaults[2] -Path 'immutability.state' -Value 'Disabled'
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].severity | Should -BeExactly 'high'
        $run.Result.findings[0].resourceRef | Should -Match '/vaults/rsv-fixture-03\z'
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('high rsv-fixture-03', 'medium rsv-fixture-01')
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'vault-limit'
    }

    It 'breaks a tie of severity by the check id: the duration finding of the second vault comes before the state finding of the first' {
        $facts = New-VaultSecurityFacts -Count 2 -Change @{ 'immutability.state' = 'Unlocked'; 'immutability.configuration' = 'AsPerPolicy' }
        Set-VaultFact -Vault $facts.vaults[1] -Path 'immutability.state' -Value 'Locked'
        Set-VaultFact -Vault $facts.vaults[1] -Path 'immutability.configuration' -Value 'TimeBased'
        Set-VaultFact -Vault $facts.vaults[1] -Path 'immutability.durationInDays' -Value 10
        Set-VaultFact -Vault $facts.vaults[1] -Path 'immutability.longestPolicyRetentionDays' -Value 30
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.id }) | Should -BeExactly @('medium vault-immutability.duration', 'medium vault-immutability.state')
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].id | Should -BeExactly 'vault-immutability.duration'
    }

    It 'breaks a tie of severity and check id by the vault id and not by the order in which the facts list the vaults' {
        $facts = New-VaultSecurityFacts -Count 3 -Change @{ 'immutability.state' = 'Disabled' }
        $facts.vaults = @($facts.vaults[2], $facts.vaults[0], $facts.vaults[1])
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 2 }
        @($run.Artifact.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02', 'rsv-fixture-03')
        @($run.Result.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02')
    }

    It 'compares the vault id ordinally, as the text it is: an upper case letter sorts before a lower case one, whatever the culture says' {
        $facts = New-VaultSecurityFacts -Count 2 -Change @{ 'immutability.state' = 'Disabled' }
        $first = $facts.vaults[0]
        $second = $facts.vaults[1]
        $first.id = $first.id.Substring(0, $first.id.LastIndexOf('/') + 1) + 'rsv-fixture-b'
        $second.id = $second.id.Substring(0, $second.id.LastIndexOf('/') + 1) + 'rsv-Fixture-b'
        $first.name = 'rsv-fixture-b'
        $second.name = 'rsv-Fixture-b'
        $run = Invoke-Case -Facts $facts
        @($run.Artifact.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-Fixture-b', 'rsv-fixture-b')
    }
}

Describe 'vault-immutability: a value that is not understood, a read error and a denied read are never a pass' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'counts a vault whose state is <Case> as failed, with coverage partial and no finding' -ForEach $script:UnknownCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.state' = $Value })
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $run.Result.coverage.scope.inspected | Should -Be 0
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'counts a vault without the fact <Remove> as failed, with coverage partial' -ForEach @(@{ Remove = 'immutability' }, @{ Remove = 'immutability.state' }) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Remove @($Remove))
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'counts a vault with <Case> as failed with the reason <Reason>, and still reports what was read' -ForEach $script:ReadErrorCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 1
    }

    It 'keeps the more important failure of a vault that has <Case> and a read error: the reason is <Reason>' -ForEach @(
        @{ Case = 'a state that is not understood'; Change = @{ 'immutability.state' = 'Bogus' }; Entry = @('rbac'); Reason = 'rbac' }
        @{ Case = 'a state that is not understood'; Change = @{ 'immutability.state' = 'Bogus' }; Entry = @('timeout'); Reason = 'timeout' }
        @{ Case = 'a state that is not understood'; Change = @{ 'immutability.state' = 'Bogus' }; Entry = @('boom'); Reason = 'engine-error' }
        @{ Case = 'a state that is not understood'; Change = @{ 'immutability.state' = 'Bogus' }; Entry = @('rbac', 'timeout'); Reason = 'timeout' }
        @{ Case = 'a state that is not understood'; Change = @{ 'immutability.state' = 'Bogus' }; Entry = @('timeout', 'rbac'); Reason = 'timeout' }
        @{ Case = 'a period that cannot be compared'; Change = @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = $null; 'immutability.longestPolicyRetentionDays' = 35 }; Entry = @('rbac'); Reason = 'rbac' }
        @{ Case = 'a period that cannot be compared'; Change = @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = $null; 'immutability.longestPolicyRetentionDays' = 35 }; Entry = @('timeout'); Reason = 'timeout' }
        @{ Case = 'a period that cannot be compared'; Change = @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = $null; 'immutability.longestPolicyRetentionDays' = 35 }; Entry = @('boom'); Reason = 'engine-error' }
        @{ Case = 'a period that cannot be compared'; Change = @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = $null; 'immutability.longestPolicyRetentionDays' = 35 }; Entry = @('rbac', 'timeout'); Reason = 'timeout' }
    ) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -ReadError $Entry -Change $Change)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
    }

    It 'counts a vault whose finding cannot be built as failed, and does not throw' {
        Mock New-PostureFinding { [pscustomobject]@{ id = $Check; title = 'no severity' } }
        $run = Invoke-Case
        $run.Count | Should -Be 1
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'keeps going when one vault of three fails: two are inspected and one failed' {
        $facts = New-VaultSecurityFacts -Count 3
        $facts.vaults[1].facts.immutability.state = 'Unknown'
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

Describe 'vault-immutability: the provider rule (skeleton)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'gives not-applicable(provider-not-azure-backup) before any read for <Case>' -ForEach $script:ProviderCase {
        $argument = @{}
        if ($Provider.Length -gt 0) { $argument['Provider'] = $Provider }
        if ($Partner.Length -gt 0) { $argument['Partner'] = $Partner }
        $manifest = New-VaultSecurityManifest @argument
        $run = Invoke-Case -Manifest $manifest
        $run.Result.coverage.state | Should -BeExactly 'not-applicable'
        $run.Result.coverage.reason | Should -BeExactly 'provider-not-azure-backup'
        @($run.Result.findings).Count | Should -Be 0
        $VaultTest.FactsCall.Count | Should -Be 0
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
    }

    It 'applies to <Case>' -ForEach @(
        @{ Case = 'a manifest with no provider'; Shape = 'empty' }
        @{ Case = 'azure-backup'; Shape = 'azure-backup' }
        @{ Case = 'a manifest that has no source section'; Shape = 'plain' }
    ) {
        $manifest = switch ($Shape) {
            'plain' { [pscustomobject]@{ spec = [pscustomobject]@{ validation = [pscustomobject]@{} } } }
            'azure-backup' { New-VaultSecurityManifest -Provider 'azure-backup' }
            default { New-VaultSecurityManifest }
        }
        $run = Invoke-Case -Manifest $manifest
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $VaultTest.FactsCall.Count | Should -Be 1
    }

    It 'reads backupProvider before the deprecated backupPartner' {
        $run = Invoke-Case -Manifest (New-VaultSecurityManifest -Provider 'azure-backup' -Partner 'contoso-backup')
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }
}

Describe 'vault-immutability: the options (skeleton)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'gives unavailable(customer-config) for <Case>, and reads nothing' -ForEach $script:OptionCase {
        $run = Invoke-Case -Option @{ $Name = $Value }
        $run.Result.coverage.state | Should -BeExactly 'unavailable'
        $run.Result.coverage.reason | Should -BeExactly 'customer-config'
        $VaultTest.FactsCall.Count | Should -Be 0
    }

    It 'hands the vault limit and the vault ids to the facts library' {
        $id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01'
        [void](Invoke-Case -Option @{ maxVaults = 7; vaultIds = @($id) })
        $VaultTest.FactsCall[0].Option['maxVaults'] | Should -Be 7
        @($VaultTest.FactsCall[0].Option['vaultIds']).Count | Should -Be 1
        $VaultTest.FactsCall[0].Option['vaultIds'][0] | Should -BeExactly $id
    }

    It 'hands the default vault limit and no vault ids to the facts library when the options name none' {
        [void](Invoke-Case)
        $VaultTest.FactsCall[0].Option['maxVaults'] | Should -Be 25
        $VaultTest.FactsCall[0].Option.ContainsKey('vaultIds') | Should -BeFalse
    }

    It 'accepts the largest values of every option' {
        $run = Invoke-Case -Option @{ maxVaults = 100; maxFindings = 1000; vaultIds = @(1..100 | ForEach-Object { "/subscriptions/x/$_" }); overrides = @(1..50 | ForEach-Object { [pscustomobject]@{ checkId = 'x'; vaultId = '*'; reason = 'accepted' } }) }
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'refuses one vault id more than 100 and one override more than 50: <Name>' -ForEach @(
        @{ Name = 'vaultIds'; Count = 101 }
        @{ Name = 'overrides'; Count = 51 }
    ) {
        $items = @(1..$Count | ForEach-Object { if ($Name -ceq 'vaultIds') { "/subscriptions/x/$_" } else { [pscustomobject]@{ checkId = 'x' } } })
        (Invoke-Case -Option @{ $Name = $items }).Result.coverage.reason | Should -BeExactly 'customer-config'
    }

    It 'stops at maxVaults: two of three vaults are inspected, one is skipped, and the coverage is partial(vault-limit)' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Count 3) -Option @{ maxVaults = 2 }
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'vault-limit'
        $run.Result.coverage.scope.total | Should -Be 3
        $run.Result.coverage.scope.inspected | Should -Be 2
        $run.Result.coverage.scope.skipped | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 2
    }

    It 'stops at maxFindings: one finding is reported of three, the artifact keeps all three, and the coverage is partial(vault-limit)' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Count 3) -Option @{ maxFindings = 1 }
        @($run.Result.findings).Count | Should -Be 1
        @($run.Artifact.findings).Count | Should -Be 3
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'vault-limit'
    }

    It 'is complete when the findings are exactly as many as maxFindings allows' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Count 3) -Option @{ maxFindings = 3 }
        @($run.Result.findings).Count | Should -Be 3
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }
}

Describe 'vault-immutability: the coverage of the facts and the baseline (skeleton)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'gives <State>(<Reason>) when the facts library says <Case>' -ForEach $script:FactsCoverageCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Coverage ([pscustomobject]$Coverage))
        $run.Result.coverage.state | Should -BeExactly $State
        $run.Result.coverage.reason | Should -BeExactly $Reason
    }

    It 'counts the vaults that the facts library skipped' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Coverage ([pscustomobject]@{ state = 'partial'; reason = 'vault-limit'; scope = [pscustomobject]@{ skipped = 4 } }))
        $run.Result.coverage.scope.skipped | Should -Be 4
        $run.Result.coverage.scope.total | Should -Be 5
        $run.Result.coverage.scope.inspected | Should -Be 1
    }

    It 'gives unavailable(no-vaults-found) when the facts hold no vault, however the coverage reads' {
        $facts = New-VaultSecurityFacts
        $facts.vaults = @()
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.state | Should -BeExactly 'unavailable'
        $run.Result.coverage.reason | Should -BeExactly 'no-vaults-found'
    }

    It 'gives unavailable(<Reason>) when the facts library throws <Case>' -ForEach $script:ThrowCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFailure -Kind $Kind)
        $run.Count | Should -Be 1
        $run.Result.coverage.state | Should -BeExactly 'unavailable'
        $run.Result.coverage.reason | Should -BeExactly $Reason
    }

    It 'gives unavailable(baseline-invalid) when the baseline cannot be read, and reads no vault' {
        $VaultTest.BaselineError = [System.InvalidOperationException]::new('the baseline is invalid')
        $run = Invoke-Case
        $run.Result.coverage.state | Should -BeExactly 'unavailable'
        $run.Result.coverage.reason | Should -BeExactly 'baseline-invalid'
        $VaultTest.FactsCall.Count | Should -Be 0
    }

    It 'names the baseline that it used in the sources of the result' {
        (Invoke-Case).Result.module.sources -join '|' | Should -BeExactly 'baseline forge-protection-baseline 1.0.0'
    }
}

Describe 'vault-immutability: the overrides (skeleton)' {

    BeforeAll {
        $script:Override = [pscustomobject]@{ checkId = 'vault-immutability.state'; vaultId = '*'; reason = 'accepted'; approvedBy = 'owner'; approvedAtUtc = '2026-11-01T00:00:00Z'; expiresUtc = '2026-12-01T00:00:00Z' }
    }

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'does not call Resolve-PostureOverride when the options hold no override' {
        [void](Invoke-Case)
        [void](Invoke-Case -Option @{ overrides = @() })
        $VaultTest.OverrideCall.Count | Should -Be 0
    }

    It 'hands the findings and the overrides to Resolve-PostureOverride, lowers the finding that an override covers and writes the applied override to the artifact' {
        $run = Invoke-Case -Option @{ overrides = @($script:Override) }
        $VaultTest.OverrideCall.Count | Should -Be 1
        $VaultTest.OverrideCall[0].Findings.Count | Should -Be 1
        $VaultTest.OverrideCall[0].Overrides.Count | Should -Be 1
        (Get-Finding -Run $run -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'info'
        @($run.Artifact.overrides).Count | Should -Be 1
        $run.Artifact.overrides[0].checkId | Should -BeExactly 'vault-immutability.state'
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'passes an override that is a dictionary as well as one that is an object' {
        $run = Invoke-Case -Option @{ overrides = @(@{ checkId = 'vault-immutability.state'; vaultId = '*'; reason = 'x' }) }
        $VaultTest.OverrideCall.Count | Should -Be 1
        $run.Count | Should -Be 1
    }

    It 'leaves the finding as it was and adds the finding that the function returns for a rejected override' {
        $rejected = [pscustomobject]@{ checkId = 'vault-immutability.state'; vaultId = '*'; reason = 'reject-me' }
        $run = Invoke-Case -Option @{ overrides = @($rejected) }
        (Get-Finding -Run $run -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'high'
        (Get-Finding -Run $run -Check 'override-invalid').Count | Should -Be 1
        (Get-Finding -Run $run -Check 'override-invalid')[0].severity | Should -BeExactly 'medium'
        @($run.Artifact.overrides).Count | Should -Be 0
    }

    It 'keeps the findings and says partial(engine-error) when Resolve-PostureOverride throws' {
        $VaultTest.OverrideError = [System.InvalidOperationException]::new('the overrides cannot be judged')
        $run = Invoke-Case -Option @{ overrides = @($script:Override) }
        (Get-Finding -Run $run -Check 'vault-immutability.state')[0].severity | Should -BeExactly 'high'
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
    }
}

Describe 'vault-immutability: the result and the artifact (skeleton)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'returns one valid native result with the module id, the stage, the class and the pointer to its artifact' {
        $run = Invoke-Case
        $run.Count | Should -Be 1
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $run.Result.schemaVersion | Should -BeExactly '2.0'
        $run.Result.stage | Should -BeExactly 'protect'
        $run.Result.module.id | Should -BeExactly 'vault-immutability'
        $run.Result.module.class | Should -BeExactly 'protection-posture'
        $run.Result.coverage.scope.unit | Should -BeExactly 'vaults'
        $run.Result.evidence.artifactPath | Should -BeExactly 'posture/vault-immutability.json'
        @($run.Result.measurements).Count | Should -Be 0
    }

    It 'writes the artifact, and only the artifact: moduleId, checkedAt, the owned fact of each vault, the findings, the applied overrides and the coverage' {
        $run = Invoke-Case
        $run.File.Count | Should -Be 1
        $run.File[0] | Should -BeExactly 'posture/vault-immutability.json'
        $run.Artifact.moduleId | Should -BeExactly 'vault-immutability'
        $run.ArtifactText | Should -Match '"checkedAt":\s*"\d{4}-\d{2}-\d{2}T[\d:.]+Z"'
        @($run.Artifact.vaults).Count | Should -Be 1
        $run.Artifact.vaults[0].type | Should -BeExactly 'Microsoft.RecoveryServices/vaults'
        $run.Artifact.vaults[0].immutability.state | Should -BeExactly 'Disabled'
        @($run.Artifact.findings).Count | Should -Be 1
        $run.Artifact.coverage.state | Should -BeExactly 'complete'
        ($run.Artifact.vaults[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,type,immutability'
    }

    It 'writes an artifact for a run that is not applicable, and for one that is unavailable' {
        $run = Invoke-Case -Manifest (New-VaultSecurityManifest -Provider 'mars')
        $run.File[0] | Should -BeExactly 'posture/vault-immutability.json'
        $run.Artifact.coverage.state | Should -BeExactly 'not-applicable'
        $VaultTest.BaselineError = [System.InvalidOperationException]::new('the baseline is invalid')
        (Invoke-Case).Artifact.coverage.reason | Should -BeExactly 'baseline-invalid'
    }

    It 'writes nothing under -WhatIf and still returns the result' {
        $run = Invoke-Case -PassWhatIf
        $run.Count | Should -Be 1
        $run.File.Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
    }

    It 'says that the artifact was not written, and still returns the result, when the folder cannot be written' {
        $folder = Join-Path $TestDrive 'blocked'
        [void][System.IO.Directory]::CreateDirectory($folder)
        [System.IO.File]::WriteAllText((Join-Path $folder 'posture'), 'a file stands where the folder should be')
        $VaultTest.FactsAnswer = New-VaultSecurityFacts
        $run = Invoke-VaultModuleRun -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $folder)
        $run.Count | Should -Be 1
        $run.Warning.Count | Should -BeGreaterThan 0
        $run.Result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'holds no key address or token in the result: the findings carry a resource id, words and a link to the documentation only' {
        $text = ConvertTo-Json -InputObject (Invoke-Case).Result -Depth 20
        $text | Should -Not -Match 'https?://(?!learn\.microsoft\.com/)'
        $text | Should -Not -Match '(?i)bearer|token|secret|password'
    }
}

Describe 'vault-immutability: -Preflight (skeleton)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'answers ok with one row when a vault is found, and reads the vaults once' {
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'no-vaults-found'
        $rows[0].ok | Should -BeTrue
        $rows[0].kind | Should -BeExactly 'rbac'
        $VaultTest.FactsCall.Count | Should -Be 1
    }

    It 'answers not ok with a remediation when no vault can be found: <Case>' -ForEach @(
        @{ Case = 'the facts hold no vault'; Kind = 'none' }
        @{ Case = 'the facts library throws a denied read'; Kind = 'denied' }
    ) {
        $VaultTest.FactsAnswer = $(if ($Kind -ceq 'none') { [pscustomobject]@{ vaults = @(); coverage = [pscustomobject]@{ state = 'unavailable'; reason = 'no-vaults-found' } } } else { New-VaultSecurityFailure -Kind $Kind })
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows[0].ok | Should -BeFalse
        $rows[0].id | Should -BeExactly 'no-vaults-found'
        $rows[0].remediation.Length | Should -BeGreaterThan 0
    }

    It 'answers ok and reads nothing for a manifest that names another provider' {
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive -Manifest (New-VaultSecurityManifest -Provider 'partner:contoso-backup'))
        $rows[0].ok | Should -BeTrue
        $VaultTest.FactsCall.Count | Should -Be 0
    }

    It 'answers customer-config and reads nothing for an option that cannot be used' {
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive) -Option @{ maxVaults = 0 }
        $rows[0].ok | Should -BeFalse
        $rows[0].id | Should -BeExactly 'customer-config'
        $VaultTest.FactsCall.Count | Should -Be 0
    }

    It 'writes nothing, not even the artifacts folder' {
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void](Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $folder))
        Test-Path -LiteralPath $folder | Should -BeFalse
    }

    It 'lets the typed deadline error through, so that the orchestrator reads it as a timeout' {
        $VaultTest.FactsAnswer = New-VaultSecurityFailure -Kind 'deadline'
        { Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive) } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
    }
}

Describe 'vault-immutability: the reason of the coverage of the facts is one that Get-VaultFacts writes' {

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

Describe 'vault-immutability: the words of the facts are read as they are written' {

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

Describe 'vault-immutability: the type of a vault is one of the two documented types' {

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

Describe 'vault-immutability: the artifact writes a documented value or the documented unknown for each member of the fact' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It '<Case>, the artifact is valid under the real schema, and the vault is judged accordingly' -ForEach $script:ArtifactMemberCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change $Change -Remove $Remove)
        $fact = $run.Artifact.vaults[0].immutability
        if ('<omitted>' -ceq $Written) { $fact.PSObject.Properties.Name | Should -Not -Contain $Member }
        else {
            $fact.PSObject.Properties.Name | Should -Contain $Member
            if ($null -eq $Written) { $fact.$Member | Should -BeNullOrEmpty } else { $fact.$Member | Should -BeExactly $Written }
        }
        if ($Written -is [int] -or $Written -is [long]) { $run.ArtifactText | Should -Match ('"{0}":\s*{1}[,\s}}]' -f $Member, $Written) -Because 'a whole number is written as an integer, with no point and no exponent' }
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
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability' = $Value })
        $run.Artifact.vaults[0].PSObject.Properties.Name | Should -Not -Contain 'immutability'
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'keeps the finding of a vault whose fact holds a value that is not documented: the artifact is repaired, the finding of the words that were read stays' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Unlocked'; 'immutability.evidence' = 'Read' })
        $finding = Get-Finding -Run $run -Check 'vault-immutability.state'
        $finding.Count | Should -Be 1
        $finding[0].severity | Should -BeExactly 'medium'
        $run.Artifact.vaults[0].immutability.state | Should -BeExactly 'Unlocked'
        $run.Artifact.vaults[0].immutability.PSObject.Properties.Name | Should -Not -Contain 'evidence'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'holds the words and the types of the real schema for the immutability fact: the documented values of these rows are the schema''s' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'))) -Depth 30
        $fact = $schema.'$defs'.immutability
        ($fact.properties.state.enum -join ',') | Should -BeExactly 'Disabled,Unlocked,Locked,Unknown'
        (@($fact.properties.configuration.enum | ForEach-Object { if ($null -eq $_) { 'null' } else { $_ } }) -join ',') | Should -BeExactly 'AsPerPolicy,TimeBased,null'
        ($fact.properties.evidence.enum -join ',') | Should -BeExactly 'read,absent'
        foreach ($name in @('durationInDays', 'longestPolicyRetentionDays')) {
            ($fact.properties.$name.type -join ',') | Should -BeExactly 'integer,null'
            $fact.properties.$name.minimum | Should -Be 0
        }
        (@($fact.required) -join ',') | Should -BeExactly 'state,configuration,durationInDays,longestPolicyRetentionDays'
    }
}

Describe 'vault-immutability: the detail of a finding fits the 80 characters that the title keeps' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    # New-PostureFinding cuts a detail of more than 80 characters in the middle of a word. The details of this module are the word of the state (8 characters at most) and the one of the
    # duration check, which holds two whole numbers: the longest text that the module can build is the one for the two largest numbers that a period can hold (79 characters). The negative
    # numbers are the widest text but no period (the schema holds a whole number of at least 0), so the vault is a failed unit as well, and the finding of the numbers stays.
    It 'builds a duration detail that fits the 80 characters that the title keeps, for the longest numbers that a period can hold: <Case>' -ForEach @(
        @{ Case = 'two positive numbers of 19 digits'; Duration = 9100000000000000000; Longest = 9200000000000000000; Text = 'duration 9100000000000000000 days, longest retention 9200000000000000000 days'; Failed = 0 }
        @{ Case = 'two negative numbers of 20 characters'; Duration = -9200000000000000000; Longest = -9100000000000000000; Text = 'duration -9200000000000000000 days, longest retention -9100000000000000000 days'; Failed = 1 }
    ) {
        $facts = New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = $Duration; 'immutability.longestPolicyRetentionDays' = $Longest }
        $run = Invoke-Case -Facts $facts
        $call = @($VaultTest.FindingCall | Where-Object { $_.Check -ceq 'vault-immutability.duration' })
        $call.Count | Should -Be 1
        $call[0].Detail | Should -BeExactly $Text
        $call[0].Detail.Length | Should -BeLessOrEqual 80
        (Get-Finding -Run $run -Check 'vault-immutability.duration')[0].title | Should -Match ([regex]::Escape("($Text)") + '\z')
        $run.Result.coverage.scope.failed | Should -Be $Failed
        $run.Result.coverage.state | Should -BeExactly $(if ($Failed -eq 1) { 'partial' } else { 'complete' })
    }

    # The two numbers are cast to a long, which keeps the detail within the width above. A number that a long cannot hold makes that cast throw, so the vault is failed (engine-error, as a vault that
    # cannot be read is) and no detail, of any width, is built; the facts library does not write such a number today (the period is not read yet).
    It 'fails the vault, and builds no detail, when a number of the period is beyond what a long holds: <Case>' -ForEach @(
        @{ Case = 'both numbers'; Duration = 1e30; Longest = 2e30 }
        @{ Case = 'the longest retention only'; Duration = 9.2e18; Longest = 9.3e18 }
        @{ Case = 'the duration only (a negative one)'; Duration = -1e30; Longest = 5 }
    ) {
        $facts = New-VaultSecurityFacts -Change @{ 'immutability.state' = 'Locked'; 'immutability.configuration' = 'TimeBased'; 'immutability.durationInDays' = $Duration; 'immutability.longestPolicyRetentionDays' = $Longest }
        $run = Invoke-Case -Facts $facts
        @($VaultTest.FindingCall | Where-Object { $_.Check -ceq 'vault-immutability.duration' }).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $run.Result.coverage.scope.inspected | Should -Be 0
        @($run.Result.findings).Count | Should -Be 0
    }
}

Describe 'vault-immutability: the real libraries are imported when no posture function is defined (skeleton)' {

    It 'imports VaultFacts.psm1 and ProtectionPosture.psm1 from the lib folder, so that the planted Get-VaultFacts answers' {
        $answer = Invoke-VaultModuleInChild -RepoRoot $script:RepoRoot -Script $script:Path -Work $TestDrive
        $answer.Ok | Should -BeTrue -Because $answer.Output
        $answer.defined | Should -Be 0
        $answer.count | Should -Be 1
        $answer.id | Should -BeExactly 'vault-immutability'
        $answer.state | Should -BeExactly 'unavailable'
        $answer.reason | Should -BeExactly 'no-vaults-found'
    }
}

Describe 'vault-immutability: the real libraries (the real answer of Get-VaultFacts, the real findings, the real resolver, the real artifact schema)' {

    BeforeAll {
        $script:RealFacts = New-VaultSecurityRealFacts
        $script:RealNoVault = New-VaultSecurityRealFacts -NoVault
        $script:OverrideNow = [datetime]::UtcNow
    }

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'has facts fixtures whose members are those of the real answer of Get-VaultFacts: <Kind>' -ForEach @(
        @{ Kind = 'a Recovery Services vault'; Fixture = 'facts-recovery-services.json'; Type = 'Microsoft.RecoveryServices/vaults' }
        @{ Kind = 'a Backup vault'; Fixture = 'facts-backup-vault-synthetic.json'; Type = 'Microsoft.DataProtection/backupVaults' }
    ) {
        $mine = (Read-VaultSecurityFixture -Name $Fixture).vaults[0]
        $real = @($script:RealFacts.vaults | Where-Object { $_.type -ceq $Type })[0]
        (@(Get-VaultSecurityMemberPath -Value $real) | Sort-Object) -join ',' | Should -BeExactly ((@(Get-VaultSecurityMemberPath -Value $mine) | Sort-Object) -join ',')
    }

    It 'compares the registry as data with the shipped baseline for the checks of this module' {
        @(Get-VaultSecurityRegistryDifference -Check 'vault-immutability.state', 'vault-immutability.duration') | Should -BeNullOrEmpty
    }

    It 'reads the real answer: Unlocked on the Backup vault gives medium, and Disabled (the setting is absent) on the Recovery Services vault gives high' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealFacts)
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 2
        $finding = Get-Finding -Run $run -Check 'vault-immutability.state'
        $finding.Count | Should -Be 2
        $backup = @($finding | Where-Object { $_.resourceRef -cmatch '/backupVaults/bv-main\z' })[0]
        $backup.severity | Should -BeExactly 'medium'
        $backup.title | Should -Match '\(Unlocked\)\z'
        $recovery = @($finding | Where-Object { $_.resourceRef -cmatch '/vaults/rsv-main\z' })[0]
        $recovery.severity | Should -BeExactly 'high'
        $recovery.title | Should -Match '\(Disabled\)\z'
        $run.Artifact.vaults[1].immutability.evidence | Should -BeExactly 'absent'
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
    }

    It 'writes an artifact that the real schema accepts: <Case>' -ForEach @(
        @{ Case = 'a complete result'; Kind = 'complete' }
        @{ Case = 'a partial result (a vault whose read was denied)'; Kind = 'partial' }
        @{ Case = 'an unavailable result (no vault in the subscription)'; Kind = 'unavailable' }
        @{ Case = 'a not-applicable result (another backup provider)'; Kind = 'not-applicable' }
    ) {
        $answer = Copy-VaultSecurityValue -Value $(if ($Kind -ceq 'unavailable') { $script:RealNoVault } else { $script:RealFacts })
        if ($Kind -ceq 'partial') { $answer.vaults[0].readErrors = [object[]]@('rbac') }
        $manifest = $(if ($Kind -ceq 'not-applicable') { New-VaultSecurityManifest -Provider 'mars' } else { $null })
        $run = Invoke-Case -Facts $answer -Manifest $manifest
        $run.Result.coverage.state | Should -BeExactly $Kind
        $run.File | Should -Contain 'posture/vault-immutability.json'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'holds no vault name, location, subscription, tenant or key address in the artifact: the id and the type of a vault and the facts that the module owns, and a link to the documentation only' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealFacts)
        foreach ($entry in $run.Artifact.vaults) { ($entry.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,type,immutability' }
        $run.ArtifactText | Should -Not -Match '(?i)"(name|location|subscriptionId|tenantId|keyUri)"'
        $run.ArtifactText | Should -Not -Match '(?i)vault\.azure\.net'
        $run.ArtifactText | Should -Not -Match 'https?://(?!learn\.microsoft\.com/)'
    }

    It 'does not write a member of a fact that the closed schema does not list, and the artifact stays valid' {
        $answer = Copy-VaultSecurityValue -Value $script:RealFacts
        Add-Member -InputObject $answer.vaults[0].facts.immutability -NotePropertyName 'futureMember' -NotePropertyValue 'x'
        $run = Invoke-Case -Facts $answer
        $run.Artifact.vaults[0].immutability.PSObject.Properties.Name | Should -Not -Contain 'futureMember'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'leaves a fact that the facts library did not give out of the artifact, and the artifact stays valid' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Remove @('immutability'))
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Artifact.vaults[0].PSObject.Properties.Name | Should -Not -Contain 'immutability'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'writes the override that the REAL Resolve-PostureOverride applied, lowers both findings to info, and the artifact stays valid' {
        $VaultTest.RealOverride = $true
        $stamp = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        $override = @{
            checkId       = 'vault-immutability.state'
            vaultId       = '*'
            reason        = 'accepted until the vaults are replaced'
            approvedBy    = 'owner-example'
            approvedAtUtc = $script:OverrideNow.AddDays(-1).ToString($stamp, [System.Globalization.CultureInfo]::InvariantCulture)
            expiresUtc    = $script:OverrideNow.AddDays(30).ToString($stamp, [System.Globalization.CultureInfo]::InvariantCulture)
        }
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealFacts) -Option @{ overrides = @($override) }
        $run.Result.coverage.state | Should -BeExactly 'complete'
        @($run.Artifact.overrides).Count | Should -Be 1
        $run.Artifact.overrides[0].lowered | Should -Be 2
        @((Get-Finding -Run $run) | Where-Object { $_.severity -cne 'info' }).Count | Should -Be 0
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'adds the finding of a rejected override that the REAL function returns, and the artifact stays valid' {
        $VaultTest.RealOverride = $true
        $override = @{ checkId = 'vault-immutability.state'; vaultId = '*'; reason = 'a past approval'; approvedBy = 'owner-example'; approvedAtUtc = '2020-01-01T00:00:00Z'; expiresUtc = '2020-02-01T00:00:00Z' }
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealFacts) -Option @{ overrides = @($override) }
        @((Get-Finding -Run $run) | ForEach-Object { $_.id }) | Should -Contain 'override-invalid'
        @($run.Artifact.overrides).Count | Should -Be 0
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }
}

Describe 'the vault security modules: the copies of the shared blocks are the same text' {
    BeforeAll {
        $script:ProtectFolder = Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect'
        $script:BlockOf = {
            param([string]$Name, [string]$Begin, [string]$End)
            $text = [System.IO.File]::ReadAllText((Join-Path $script:ProtectFolder ($Name + '.ps1'))).Replace([string][char]13, '')
            $start = $text.IndexOf($Begin, [System.StringComparison]::Ordinal)
            $stop = $text.IndexOf($End, [System.StringComparison]::Ordinal)
            if ($start -lt 0 -or $stop -le $start) { return $null }
            $text.Substring($start, $stop - $start)
        }
    }

    AfterAll {
        Remove-Variable -Name ProtectFolder, BlockOf -Scope Script -ErrorAction SilentlyContinue
    }

    It 'has the same skeleton between the markers in the five vault security modules' {
        $blocks = [ordered]@{}
        foreach ($name in 'vault-immutability', 'vault-resource-guard', 'vault-soft-delete', 'vault-network', 'vault-cmk') {
            $blocks[$name] = & $script:BlockOf $name '# ==== skeleton of the vault security modules (begin)' '# ==== skeleton of the vault security modules (end)'
            $blocks[$name] | Should -Not -BeNullOrEmpty -Because ('{0} has both skeleton markers' -f $name)
            [string]::Equals($blocks[$name], $blocks['vault-immutability'], [System.StringComparison]::Ordinal) | Should -BeTrue -Because ('{0} holds the same skeleton as vault-immutability' -f $name)
        }
    }

    It 'has the same block of reads beyond the facts in the three modules that make one' {
        $blocks = [ordered]@{}
        foreach ($name in 'vault-resource-guard', 'vault-network', 'vault-cmk') {
            $blocks[$name] = & $script:BlockOf $name '# ==== reads that look beyond the facts (begin)' '# ==== reads that look beyond the facts (end)'
            $blocks[$name] | Should -Not -BeNullOrEmpty -Because ('{0} has both read markers' -f $name)
            [string]::Equals($blocks[$name], $blocks['vault-resource-guard'], [System.StringComparison]::Ordinal) | Should -BeTrue -Because ('{0} holds the same reads as vault-resource-guard' -f $name)
        }
    }
}
