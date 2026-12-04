#Requires -Version 7.4
#Requires -Modules Pester

# the vault-soft-delete module (src/scripts/dr-pipeline/stage-modules/protect/vault-soft-delete.ps1). The block between the skeleton markers is the
# same text in the five vault security modules and is tested once, in depth, in VaultImmutability.Tests.ps1 (the last Describe of VaultImmutability.Tests.ps1 compares the copies byte for byte); this file tests the matrix of the check registry for soft delete, the preview-region rule and the wiring of the module (its id, its
# artifact, its checks). The findings are built by the REAL New-PostureFinding (the kit forwards the call), the baseline is the shipped one as the real reader
# returns it, and one block reads the real answer of Get-VaultFacts and validates the artifact against the real schema.
# What it guards: the state check (Off takes the severity of its variant in the baseline, On is capped at low, AlwaysOn gives nothing); the retention check against
# settings.minimumSoftDeleteRetentionDays of the baseline (14 days when it names none); a Backup vault in a preview region is capped at medium by New-PostureFinding,
# because the module passes -Preview, and never gates; an unknown value, a read error and a denied read are never a pass; a check that the baseline does not list is
# not evaluated; no Azure call is made.

BeforeDiscovery {
    $script:StateCase = @(
        @{ Value = 'Off'; Severity = 'high' }
        @{ Value = 'On'; Severity = 'low' }
        @{ Value = 'AlwaysOn'; Severity = 'none' }
    )
    # The retention check: below the minimum is low; the minimum itself and more are nothing. Off has no retention to compare.
    $script:RetentionCase = @(
        @{ Case = 'On with one day less than the minimum'; State = 'On'; Days = 13; Minimum = 14; Severity = 'low' }
        @{ Case = 'On with the minimum'; State = 'On'; Days = 14; Minimum = 14; Severity = 'none' }
        @{ Case = 'On with one day more than the minimum'; State = 'On'; Days = 15; Minimum = 14; Severity = 'none' }
        @{ Case = 'On with no retention at all'; State = 'On'; Days = 0; Minimum = 14; Severity = 'low' }
        @{ Case = 'AlwaysOn with one day less than the minimum'; State = 'AlwaysOn'; Days = 13; Minimum = 14; Severity = 'low' }
        @{ Case = 'AlwaysOn with the minimum'; State = 'AlwaysOn'; Days = 14; Minimum = 14; Severity = 'none' }
        @{ Case = 'On under a baseline minimum of 30, 29 days'; State = 'On'; Days = 29; Minimum = 30; Severity = 'low' }
        @{ Case = 'On under a baseline minimum of 30, 30 days'; State = 'On'; Days = 30; Minimum = 30; Severity = 'none' }
        @{ Case = 'On under a baseline minimum of 180, 179 days'; State = 'On'; Days = 179; Minimum = 180; Severity = 'low' }
        @{ Case = 'On under the smallest minimum that the baseline allows, 1 day, with 5 days'; State = 'On'; Days = 5; Minimum = 1; Severity = 'none' }
        @{ Case = 'On under the largest minimum that the baseline allows, 365 days, with 364 days'; State = 'On'; Days = 364; Minimum = 365; Severity = 'low' }
    )
    # A minimum that the baseline names badly is the default of 14, so a retention of 13 is still reported and one of 14 is not.
    $script:BadMinimumCase = @(
        @{ Case = 'zero'; Minimum = 0 }
        @{ Case = 'negative'; Minimum = -3 }
        @{ Case = 'fractional'; Minimum = 2.5 }
        @{ Case = 'a text'; Minimum = '30' }
        @{ Case = 'a boolean'; Minimum = $true }
    )
    $script:UnknownCase = @(
        @{ Case = 'Unknown'; Value = 'Unknown' }
        @{ Case = 'the word of Recovery Services, Enabled'; Value = 'Enabled' }
        @{ Case = 'the right word in another letter case'; Value = 'on' }
        @{ Case = 'a word with a zero-width space'; Value = ('Off' + [char]0x200B) }
        @{ Case = 'a word with a soft hyphen'; Value = ('AlwaysOn' + [char]0x00AD) }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'a number'; Value = 5 }
    )
    $script:BadRetentionCase = @(
        @{ Case = 'no number'; Days = [System.DBNull]::Value }
        @{ Case = 'a text'; Days = '14' }
        @{ Case = 'a fraction'; Days = 13.5 }
        @{ Case = 'a negative number'; Days = -1 }
    )
    $script:ReadErrorCase = @(
        @{ Case = 'a denied read'; Entry = @('rbac'); Reason = 'rbac' }
        @{ Case = 'a timeout'; Entry = @('timeout'); Reason = 'timeout' }
        @{ Case = 'a read error that no word names'; Entry = @('boom'); Reason = 'engine-error' }
        @{ Case = 'a denied read and a timeout (timeout wins)'; Entry = @('rbac', 'timeout'); Reason = 'timeout' }
        @{ Case = 'a timeout and a denied read (timeout wins)'; Entry = @('timeout', 'rbac'); Reason = 'timeout' }
    )
    # The REAL New-PostureFinding takes the severity of the variant of the state that the baseline holds (Variant) and caps it at medium for a preview region (-Preview). The
    # module lowers the result to the cap of the value (On: low) and never raises it.
    $script:PreviewCase = @(
        @{ Case = 'Off under a variant of high'; State = 'Off'; Variant = 'high'; Expected = 'medium' }
        @{ Case = 'Off under a variant of critical'; State = 'Off'; Variant = 'critical'; Expected = 'medium' }
        @{ Case = 'Off under a variant of medium'; State = 'Off'; Variant = 'medium'; Expected = 'medium' }
        @{ Case = 'Off under a variant of low'; State = 'Off'; Variant = 'low'; Expected = 'low' }
        @{ Case = 'Off under a variant of info'; State = 'Off'; Variant = 'info'; Expected = 'info' }
        @{ Case = 'On under a variant of high'; State = 'On'; Variant = 'high'; Expected = 'low' }
        @{ Case = 'On under a variant of info'; State = 'On'; Variant = 'info'; Expected = 'info' }
    )
    # The same vault outside a preview region: the severity of the variant, never lowered by the preview rule (the cap of the value still applies to On).
    $script:NoPreviewCase = @(
        @{ Case = 'Off under a variant of high'; State = 'Off'; Variant = 'high'; Expected = 'high' }
        @{ Case = 'Off under a variant of critical'; State = 'Off'; Variant = 'critical'; Expected = 'critical' }
        @{ Case = 'Off under a variant of low'; State = 'Off'; Variant = 'low'; Expected = 'low' }
        @{ Case = 'On under a variant of high'; State = 'On'; Variant = 'high'; Expected = 'low' }
    )
    $script:MergeCase = @(
        foreach ($unclear in @(
                @{ What = 'a state that is not understood'; Name = 'facts-recovery-services.json'; Change = @{ 'softDelete.state' = 'Bogus' } }
                @{ What = 'a previewRegion that is not a boolean'; Name = 'facts-backup-vault-synthetic.json'; Change = @{ 'softDelete.state' = 'Off'; 'softDelete.previewRegion' = 'yes' } }
                @{ What = 'a retention that is not a whole number'; Name = 'facts-recovery-services.json'; Change = @{ 'softDelete.state' = 'On'; 'softDelete.retentionDays' = 13.5 } }
            )) {
            foreach ($read in $script:ReadErrorCase) {
                @{ Case = $unclear.What; Name = $unclear.Name; Change = $unclear.Change; Entry = $read.Entry; Reason = $read.Reason }
            }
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
    # The artifact is closed (posture-module-artifact.schema.json), and each member of the softDelete fact is one of its documented values or its documented unknown, whatever the facts library says:
    # the state Off, On, AlwaysOn or Unknown; the retention a whole number of days of at least 0, or null; previewRegion a boolean, whose unknown is false (the unknown fact of the reader). A value
    # that is not documented (another letter case, a text that is no word, an empty text, a number or a boolean where a word is, a fraction, a negative number, a text or a boolean where a whole number
    # is, a text where a boolean is) is written as the unknown and the vault is a failed unit, partial(engine-error), whether or not the module reads that member for a finding (the retention is read
    # for On and AlwaysOn only). A retention that is null or missing is the unknown that the schema allows, and a previewRegion that is null or
    # missing is "not a preview region" (the module reads it so, and the vault is not failed for it). Written is what the artifact holds at the member; Failed is 1 when the vault is a failed unit.
    $wrongWord = @(
        @{ Label = "'Foo'"; Value = 'Foo' }
        @{ Label = 'an empty text'; Value = '' }
        @{ Label = 'a number'; Value = 5 }
        @{ Label = 'a boolean'; Value = $true }
        @{ Label = 'null'; Value = $null }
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
        foreach ($word in @('Off', 'On', 'AlwaysOn', 'Unknown')) {
            @{ Case = "state $word is documented and is written as it is"; Member = 'state'; Change = @{ 'softDelete.state' = $word }; Remove = @(); Written = $word; Failed = [int]($word -ceq 'Unknown') }
            @{ Case = "state '$($word.ToLowerInvariant())' is not the word ${word}: written Unknown"; Member = 'state'; Change = @{ 'softDelete.state' = $word.ToLowerInvariant() }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        foreach ($wrong in $wrongWord) {
            @{ Case = "state $($wrong.Label) is no word: written Unknown"; Member = 'state'; Change = @{ 'softDelete.state' = $wrong.Value }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        @{ Case = 'state that the fact does not carry is no word: written Unknown'; Member = 'state'; Change = @{}; Remove = @('softDelete.state'); Written = 'Unknown'; Failed = 1 }
        @{ Case = 'retentionDays 14 is a whole number of at least 0 and is written as it is'; Member = 'retentionDays'; Change = @{ 'softDelete.retentionDays' = 14 }; Remove = @(); Written = 14; Failed = 0 }
        @{ Case = 'retentionDays 0 is a whole number of at least 0 and is written as it is'; Member = 'retentionDays'; Change = @{ 'softDelete.retentionDays' = 0 }; Remove = @(); Written = 0; Failed = 0 }
        @{ Case = 'retentionDays 365 is a whole number of at least 0 and is written as it is'; Member = 'retentionDays'; Change = @{ 'softDelete.retentionDays' = 365 }; Remove = @(); Written = 365; Failed = 0 }
        @{ Case = 'retentionDays 365.0 (a whole number held as a double) is written as the whole number 365'; Member = 'retentionDays'; Change = @{ 'softDelete.retentionDays' = 365.0 }; Remove = @(); Written = 365; Failed = 0 }
        @{ Case = 'retentionDays 9.1e18 (a whole number that a double holds above 2^53) is written as the integer 9100000000000000000'; Member = 'retentionDays'; Change = @{ 'softDelete.retentionDays' = 9.1e18 }; Remove = @(); Written = 9100000000000000000; Failed = 0 }
        @{ Case = 'retentionDays 9223372036854774784 (the largest double below 2^63) is a whole number that a long holds and is written as it is'; Member = 'retentionDays'; Change = @{ 'softDelete.retentionDays' = 9223372036854774784.0 }; Remove = @(); Written = 9223372036854774784; Failed = 0 }
        @{ Case = 'retentionDays 9223372036854775808 (2^63, the first number that no long holds) is no whole number that the schema holds: written null'; Member = 'retentionDays'; Change = @{ 'softDelete.retentionDays' = 9223372036854775808.0 }; Remove = @(); Written = $null; Failed = 1 }
        @{ Case = 'retentionDays null with soft delete Off is the unknown that the schema allows: written null'; Member = 'retentionDays'; Change = @{ 'softDelete.state' = 'Off'; 'softDelete.retentionDays' = $null }; Remove = @(); Written = $null; Failed = 0 }
        @{ Case = 'retentionDays that the fact does not carry, with soft delete Off, is null'; Member = 'retentionDays'; Change = @{ 'softDelete.state' = 'Off' }; Remove = @('softDelete.retentionDays'); Written = $null; Failed = 0 }
        @{ Case = 'retentionDays null with soft delete On is written null, and the retention check fails the vault'; Member = 'retentionDays'; Change = @{ 'softDelete.retentionDays' = $null }; Remove = @(); Written = $null; Failed = 1 }
        foreach ($wrong in $wrongCount) {
            @{ Case = "retentionDays $($wrong.Label) with soft delete On is no whole number of at least 0: written null"; Member = 'retentionDays'; Change = @{ 'softDelete.retentionDays' = $wrong.Value }; Remove = @(); Written = $null; Failed = 1 }
            @{ Case = "retentionDays $($wrong.Label) with soft delete Off (the retention is not read) is no whole number of at least 0: written null"; Member = 'retentionDays'; Change = @{ 'softDelete.state' = 'Off'; 'softDelete.retentionDays' = $wrong.Value }; Remove = @(); Written = $null; Failed = 1 }
        }
        @{ Case = 'previewRegion true is a boolean and is written as it is'; Member = 'previewRegion'; Change = @{ 'softDelete.previewRegion' = $true }; Remove = @(); Written = $true; Failed = 0 }
        @{ Case = 'previewRegion false is a boolean and is written as it is'; Member = 'previewRegion'; Change = @{ 'softDelete.previewRegion' = $false }; Remove = @(); Written = $false; Failed = 0 }
        @{ Case = 'previewRegion null is not a preview region: written false, and the vault is not failed'; Member = 'previewRegion'; Change = @{ 'softDelete.previewRegion' = $null }; Remove = @(); Written = $false; Failed = 0 }
        @{ Case = 'previewRegion that the fact does not carry is not a preview region: written false, and the vault is not failed'; Member = 'previewRegion'; Change = @{}; Remove = @('softDelete.previewRegion'); Written = $false; Failed = 0 }
        foreach ($wrong in @(@{ Label = "the text 'true'"; Value = 'true' }, @{ Label = "the text 'false'"; Value = 'false' }, @{ Label = 'the number 1'; Value = 1 }, @{ Label = "the text 'yes'"; Value = 'yes' })) {
            @{ Case = "previewRegion $($wrong.Label) is no boolean: written false"; Member = 'previewRegion'; Change = @{ 'softDelete.previewRegion' = $wrong.Value }; Remove = @(); Written = $false; Failed = 1 }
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
    $script:Path = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'vault-soft-delete.ps1'

    function Invoke-Case {
        param([AllowNull()][object]$Facts = $null, [hashtable]$Option = @{}, [AllowNull()][pscustomobject]$Manifest = $null, [switch]$PassWhatIf)
        Invoke-VaultSecurityCase -Path $script:Path -Root $TestDrive -Facts $Facts -Option $Option -Manifest $Manifest -PassWhatIf:$PassWhatIf
    }

    function Get-Finding {
        param([Parameter(Mandatory)][pscustomobject]$Run, [string]$Check = '')
        , (Get-VaultSecurityFinding -Run $Run -Check $Check)
    }

    function New-Soft {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Change = @{}, [string]$Name = 'facts-recovery-services.json')
        New-VaultSecurityFacts -Name $Name -Change $Change
    }
}

AfterAll {
    Uninstall-PostureStubs -State $script:StubState
    Remove-VaultSecurityOwnModule -RepoRoot $script:RepoRoot -Before $script:ModulesBefore
}

Describe 'vault-soft-delete: the state check (the value-to-severity matrix of the check registry)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reports a vault whose soft delete is <Value> with the severity <Severity>' -ForEach $script:StateCase {
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = $Value })
        $run.Count | Should -Be 1
        $finding = Get-Finding -Run $run -Check 'vault-soft-delete.state'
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

    It 'reads the observed Recovery Services vault, whose soft delete is on for 14 days, as one finding of low and a complete read' {
        $run = Invoke-Case
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $finding = Get-Finding -Run $run
        $finding.Count | Should -Be 1
        $finding[0].id | Should -BeExactly 'vault-soft-delete.state'
        $finding[0].severity | Should -BeExactly 'low'
    }

    It 'takes the severity of Off from the variant of the baseline and not from a number of its own' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-soft-delete.state' = @{ severityByDetail = @{ Off = 'critical' } } }
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = 'Off' })) -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly 'critical'
    }

    It 'takes the severity of the check for a baseline that holds no variant: Off is critical and On is lowered to low' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-soft-delete.state' = @{ severity = 'critical'; severityByDetail = $null } }
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = 'Off' })) -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly 'critical'
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = 'On' })) -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly 'low'
    }

    It 'lowers On to low when its variant says high, and never raises it above the baseline when that says info' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-soft-delete.state' = @{ severityByDetail = @{ On = 'high' } } }
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = 'On' })) -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly 'low'
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-soft-delete.state' = @{ severityByDetail = @{ On = 'info' } } }
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = 'On' })) -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly 'info'
    }

    It 'does not evaluate a state check that the baseline does not list' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-soft-delete.state')
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = 'Off' })
        (Get-Finding -Run $run -Check 'vault-soft-delete.state').Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'passes the word of the state as the detail, so that the library takes the severity of that variant: <State>' -ForEach @(
        @{ State = 'Off'; Severity = 'high' }
        @{ State = 'On'; Severity = 'low' }
    ) {
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = $State })
        $VaultTest.FindingCall[0].Detail | Should -BeExactly $State
        $finding = Get-Finding -Run $run -Check 'vault-soft-delete.state'
        $finding[0].severity | Should -BeExactly $Severity
        $finding[0].title | Should -Match ('\(' + $State + '\)\z')
    }

    It 'makes no Azure call of its own: the facts library reads, once' {
        [void](Invoke-Case)
        $VaultTest.AzureCall.Count | Should -Be 0
        $VaultTest.FactsCall.Count | Should -Be 1
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
        Should -Invoke Invoke-ScanAzGraph -Times 0 -Exactly
    }
}

Describe 'vault-soft-delete: the retention check' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reports <Case> with the severity <Severity>' -ForEach $script:RetentionCase {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Setting @{ minimumSoftDeleteRetentionDays = $Minimum }
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = $State; 'softDelete.retentionDays' = $Days })
        $finding = Get-Finding -Run $run -Check 'vault-soft-delete.retention'
        if ($Severity -ceq 'none') { $finding.Count | Should -Be 0 }
        else {
            $finding.Count | Should -Be 1
            $finding[0].severity | Should -BeExactly $Severity
        }
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'does not compare the retention of a vault whose soft delete is off' {
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = 'Off'; 'softDelete.retentionDays' = 3 })
        (Get-Finding -Run $run -Check 'vault-soft-delete.retention').Count | Should -Be 0
        (Get-Finding -Run $run -Check 'vault-soft-delete.state').Count | Should -Be 1
    }

    It 'reports both checks for a vault with soft delete on and a short retention, in the order of the report: the retention first, because the two are low and the check id decides' {
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = 7 })
        ((Get-Finding -Run $run) | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'vault-soft-delete.retention,vault-soft-delete.state'
    }

    It 'takes the minimum of 14 days when the baseline names a minimum that cannot be used: <Case>' -ForEach $script:BadMinimumCase {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Setting @{ minimumSoftDeleteRetentionDays = $Minimum }
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = 13 })) -Check 'vault-soft-delete.retention').Count | Should -Be 1
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = 14 })) -Check 'vault-soft-delete.retention').Count | Should -Be 0
    }

    It 'takes the minimum of 14 days when the baseline names none: <Case>' -ForEach @(
        @{ Case = 'the settings hold no minimum'; Remove = 'minimumSoftDeleteRetentionDays' }
        @{ Case = 'the baseline has no settings'; Remove = 'settings' }
    ) {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline
        if ($Remove -ceq 'settings') { [void]$VaultTest.BaselineAnswer.PSObject.Properties.Remove('settings') }
        else { [void]$VaultTest.BaselineAnswer.settings.PSObject.Properties.Remove($Remove) }
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = 13 })) -Check 'vault-soft-delete.retention').Count | Should -Be 1
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = 14 })) -Check 'vault-soft-delete.retention').Count | Should -Be 0
    }

    It 'takes the minimum from the settings of the baseline and not from a member of the entry of the check, which the real reader drops' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-soft-delete.retention' = @{ minimumDays = 30 } }
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = 20 })) -Check 'vault-soft-delete.retention').Count | Should -Be 0
    }

    It 'does not evaluate a retention check that the baseline does not list' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-soft-delete.retention')
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = 1 })
        (Get-Finding -Run $run -Check 'vault-soft-delete.retention').Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'reads a baseline whose checks are held in an object as it reads one that holds them in a dictionary' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -AsObject -Setting @{ minimumSoftDeleteRetentionDays = 30 }
        (Get-Finding -Run (Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = 29 })) -Check 'vault-soft-delete.retention').Count | Should -Be 1
    }
}

Describe 'vault-soft-delete: a preview region is capped at medium by New-PostureFinding, because the module passes -Preview, and never gates' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reports <Case> in a preview region with the severity <Expected>' -ForEach $script:PreviewCase {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-soft-delete.state' = @{ severityByDetail = @{ $State = $Variant } } }
        $run = Invoke-Case -Facts (New-Soft -Name 'facts-backup-vault-synthetic.json' -Change @{ 'softDelete.state' = $State })
        (Get-Finding -Run $run -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly $Expected
        $VaultTest.FindingCall[0].Preview | Should -BeTrue
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'reports <Case> outside a preview region with the severity <Expected>: the library does not lower it' -ForEach $script:NoPreviewCase {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-soft-delete.state' = @{ severityByDetail = @{ $State = $Variant } } }
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = $State })
        (Get-Finding -Run $run -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly $Expected
        $VaultTest.FindingCall[0].Preview | Should -BeFalse
    }

    It 'leaves the cap of a preview region to New-PostureFinding: a finding that the library returns as high stays high, and the cap of the value still applies (<Case>)' -ForEach @(
        @{ Case = 'Off'; State = 'Off'; Expected = 'high' }
        @{ Case = 'On'; State = 'On'; Expected = 'low' }
    ) {
        Mock New-PostureFinding {
            $VaultTest.FindingCall.Add([pscustomobject]@{ Check = $Check; Preview = [bool]$Preview; Detail = $Detail })
            [pscustomobject]@{ id = $Check; severity = 'high'; category = 'posture'; title = 'a finding'; remediation = 'fix it' }
        }
        $run = Invoke-Case -Facts (New-Soft -Name 'facts-backup-vault-synthetic.json' -Change @{ 'softDelete.state' = $State })
        (Get-Finding -Run $run -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly $Expected
        $VaultTest.FindingCall[0].Preview | Should -BeTrue
    }

    It 'does not cap a vault that is not in a preview region: Off stays high' {
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = 'Off' })
        (Get-Finding -Run $run -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly 'high'
        $VaultTest.FindingCall[0].Preview | Should -BeFalse
    }

    It 'does not cap a vault whose previewRegion is absent' {
        $facts = New-VaultSecurityFacts -Name 'facts-backup-vault-synthetic.json' -Change @{ 'softDelete.state' = 'Off' } -Remove @('softDelete.previewRegion')
        $run = Invoke-Case -Facts $facts
        (Get-Finding -Run $run -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly 'high'
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'does not read a previewRegion that is not a boolean as true or as false: <Case>' -ForEach @(
        @{ Case = 'the text true'; Value = 'true' }
        @{ Case = 'the number 1'; Value = 1 }
    ) {
        $run = Invoke-Case -Facts (New-Soft -Name 'facts-backup-vault-synthetic.json' -Change @{ 'softDelete.state' = 'Off'; 'softDelete.previewRegion' = $Value })
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $VaultTest.FindingCall[0].Preview | Should -BeFalse
    }

    It 'caps the retention finding of a preview region as well: the module passes -Preview for it too' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-soft-delete.retention' = @{ severity = 'high' } }
        $run = Invoke-Case -Facts (New-Soft -Name 'facts-backup-vault-synthetic.json' -Change @{ 'softDelete.retentionDays' = 7 })
        (Get-Finding -Run $run -Check 'vault-soft-delete.retention')[0].severity | Should -BeExactly 'medium'
        $retentionCall = @($VaultTest.FindingCall | Where-Object { $_.Check -ceq 'vault-soft-delete.retention' })
        $retentionCall.Count | Should -Be 1
        $retentionCall[0].Preview | Should -BeTrue
        $retentionCall[0].Detail | Should -BeExactly 'retention 7 days, baseline minimum 14 days'
    }

    It 'does not cap the retention finding of a vault outside a preview region' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-soft-delete.retention' = @{ severity = 'high' } }
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = 7 })
        (Get-Finding -Run $run -Check 'vault-soft-delete.retention')[0].severity | Should -BeExactly 'high'
    }

    It 'reads a preview vault and a vault outside it in one run, and caps only the first' {
        $facts = New-Soft -Name 'facts-backup-vault-synthetic.json' -Change @{ 'softDelete.state' = 'Off' }
        $second = New-VaultSecurityFacts -Change @{ 'softDelete.state' = 'Off' }
        $facts.vaults = @($facts.vaults[0], $second.vaults[0])
        $run = Invoke-Case -Facts $facts
        $finding = Get-Finding -Run $run -Check 'vault-soft-delete.state'
        $finding.Count | Should -Be 2
        @($finding | Where-Object { $_.resourceRef -ceq $facts.vaults[0].id })[0].severity | Should -BeExactly 'medium'
        @($finding | Where-Object { $_.resourceRef -ceq $facts.vaults[1].id })[0].severity | Should -BeExactly 'high'
        @($finding | ForEach-Object { $_.severity }) | Should -BeExactly @('high', 'medium') -Because 'the report lists the most severe finding first, so the capped finding of the preview vault comes second'
    }
}

Describe 'vault-soft-delete: a value that is not understood, a read error and a denied read are never a pass' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'counts a vault whose state is <Case> as failed, with coverage partial and no finding' -ForEach $script:UnknownCase {
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.state' = $Value })
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $run.Result.coverage.scope.inspected | Should -Be 0
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'counts a vault without the fact <Remove> as failed, with coverage partial' -ForEach @(@{ Remove = 'softDelete' }, @{ Remove = 'softDelete.state' }) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Remove @($Remove))
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'counts a vault whose retention is <Case> as failed, and still reports the state' -ForEach $script:BadRetentionCase {
        $days = $(if ($Days -is [System.DBNull]) { $null } else { $Days })
        $run = Invoke-Case -Facts (New-Soft -Change @{ 'softDelete.retentionDays' = $days })
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run -Check 'vault-soft-delete.state').Count | Should -Be 1
        (Get-Finding -Run $run -Check 'vault-soft-delete.retention').Count | Should -Be 0
    }

    It 'counts a vault with <Case> as failed with the reason <Reason>, and still reports what was read' -ForEach $script:ReadErrorCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 1
    }

    It 'keeps the more important failure of a vault that has <Case> and a read error: the reason is <Reason>' -ForEach $script:MergeCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Name $Name -Change $Change -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
    }

    It 'keeps going when one vault of three fails: two are inspected and one failed' {
        $facts = New-VaultSecurityFacts -Count 3
        $facts.vaults[1].facts.softDelete.state = 'Unknown'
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

Describe 'vault-soft-delete: the cut of maxFindings keeps the most severe finding' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'keeps the high finding of the last vault when maxFindings cuts to one, and the artifact holds every finding in the order of the report: severity first' {
        $facts = New-VaultSecurityFacts -Count 3
        Set-VaultFact -Vault $facts.vaults[1] -Path 'softDelete.state' -Value 'AlwaysOn'
        Set-VaultFact -Vault $facts.vaults[2] -Path 'softDelete.state' -Value 'Off'
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].severity | Should -BeExactly 'high'
        $run.Result.findings[0].resourceRef | Should -Match '/vaults/rsv-fixture-03\z'
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('high rsv-fixture-03', 'low rsv-fixture-01')
        $run.Result.coverage.reason | Should -BeExactly 'vault-limit'
    }

    It 'breaks a tie of severity by the check id: the retention finding of the second vault comes before the state finding of the first' {
        $facts = New-VaultSecurityFacts -Count 2
        Set-VaultFact -Vault $facts.vaults[1] -Path 'softDelete.state' -Value 'AlwaysOn'
        Set-VaultFact -Vault $facts.vaults[1] -Path 'softDelete.retentionDays' -Value 7
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.id }) | Should -BeExactly @('low vault-soft-delete.retention', 'low vault-soft-delete.state')
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].id | Should -BeExactly 'vault-soft-delete.retention'
    }

    It 'breaks a tie of severity and check id by the vault id and not by the order in which the facts list the vaults' {
        $facts = New-VaultSecurityFacts -Count 3 -Change @{ 'softDelete.state' = 'Off' }
        $facts.vaults = @($facts.vaults[2], $facts.vaults[0], $facts.vaults[1])
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 2 }
        @($run.Artifact.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02', 'rsv-fixture-03')
        @($run.Result.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02')
    }
}

Describe 'vault-soft-delete: the wiring of the skeleton (the skeleton itself is tested in VaultImmutability.Tests.ps1)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'returns one valid native result with the module id, the stage, the class and the pointer to its artifact' {
        $run = Invoke-Case
        $run.Count | Should -Be 1
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $run.Result.stage | Should -BeExactly 'protect'
        $run.Result.module.id | Should -BeExactly 'vault-soft-delete'
        $run.Result.module.class | Should -BeExactly 'protection-posture'
        $run.Result.coverage.scope.unit | Should -BeExactly 'vaults'
        $run.Result.evidence.artifactPath | Should -BeExactly 'posture/vault-soft-delete.json'
    }

    It 'writes the artifact, and only the artifact, with the owned fact of the vault' {
        $run = Invoke-Case
        $run.File.Count | Should -Be 1
        $run.File[0] | Should -BeExactly 'posture/vault-soft-delete.json'
        $run.Artifact.moduleId | Should -BeExactly 'vault-soft-delete'
        ($run.Artifact.vaults[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,type,softDelete'
        $run.Artifact.vaults[0].softDelete.state | Should -BeExactly 'On'
        $run.Artifact.vaults[0].softDelete.retentionDays | Should -Be 14
        @($run.Artifact.findings).Count | Should -Be 1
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
        $override = [pscustomobject]@{ checkId = 'vault-soft-delete.state'; vaultId = '*'; reason = 'accepted'; approvedBy = 'owner'; approvedAtUtc = '2026-11-01T00:00:00Z'; expiresUtc = '2026-12-01T00:00:00Z' }
        $run = Invoke-Case -Option @{ overrides = @($override) }
        (Get-Finding -Run $run -Check 'vault-soft-delete.state')[0].severity | Should -BeExactly 'info'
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
}

Describe 'vault-soft-delete: the reason of the coverage of the facts is one that Get-VaultFacts writes' {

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

Describe 'vault-soft-delete: the words of the facts are read as they are written' {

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

Describe 'vault-soft-delete: the type of a vault is one of the two documented types' {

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

Describe 'vault-soft-delete: the artifact writes a documented value or the documented unknown for each member of the fact' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It '<Case>, the artifact is valid under the real schema, and the vault is judged accordingly' -ForEach $script:ArtifactMemberCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change $Change -Remove $Remove)
        $fact = $run.Artifact.vaults[0].softDelete
        $fact.PSObject.Properties.Name | Should -Contain $Member
        if ($null -eq $Written) { $fact.$Member | Should -BeNullOrEmpty } else { $fact.$Member | Should -BeExactly $Written }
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
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'softDelete' = $Value })
        $run.Artifact.vaults[0].PSObject.Properties.Name | Should -Not -Contain 'softDelete'
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'keeps the finding and the preview cap of a vault whose retention is not documented: the artifact is repaired, the finding of the words that were read stays' {
        $facts = New-VaultSecurityFacts -Name 'facts-backup-vault-synthetic.json' -Change @{ 'softDelete.state' = 'Off'; 'softDelete.retentionDays' = 7.5 }
        $facts.vaults[0].facts.softDelete.previewRegion | Should -BeTrue
        $run = Invoke-Case -Facts $facts
        $finding = Get-Finding -Run $run -Check 'vault-soft-delete.state'
        $finding.Count | Should -Be 1
        $finding[0].severity | Should -BeExactly 'medium' -Because 'a preview region caps the finding of Off at medium'
        $run.Artifact.vaults[0].softDelete.state | Should -BeExactly 'Off'
        $run.Artifact.vaults[0].softDelete.previewRegion | Should -BeTrue
        $run.Artifact.vaults[0].softDelete.retentionDays | Should -BeNullOrEmpty
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'holds the words and the types of the real schema for the softDelete fact: the documented values of these rows are the schema''s' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'))) -Depth 30
        $fact = $schema.'$defs'.softDelete
        ($fact.properties.state.enum -join ',') | Should -BeExactly 'Off,On,AlwaysOn,Unknown'
        ($fact.properties.retentionDays.type -join ',') | Should -BeExactly 'integer,null'
        $fact.properties.retentionDays.minimum | Should -Be 0
        $fact.properties.previewRegion.type | Should -BeExactly 'boolean'
        (@($fact.required) -join ',') | Should -BeExactly 'state,retentionDays,previewRegion'
    }
}

Describe 'vault-soft-delete: the detail of a finding fits the 80 characters that the title keeps' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    # New-PostureFinding cuts a detail of more than 80 characters in the middle of a word. The detail of the state check is one word of at most 3 characters; the one of the retention check
    # holds two whole numbers, and a finding exists only for a retention below the minimum, so the longest text is the one for the two largest whole numbers of an int (59 characters).
    It 'builds a retention detail that fits the 80 characters that the title keeps, for the largest numbers that the check can hold' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Setting @{ minimumSoftDeleteRetentionDays = 2147483647 }
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'softDelete.state' = 'On'; 'softDelete.retentionDays' = 2147483646 })
        $call = @($VaultTest.FindingCall | Where-Object { $_.Check -ceq 'vault-soft-delete.retention' })
        $call.Count | Should -Be 1
        $call[0].Detail | Should -BeExactly 'retention 2147483646 days, baseline minimum 2147483647 days'
        $call[0].Detail.Length | Should -Be 59
        (Get-VaultSecurityFinding -Run $run -Check 'vault-soft-delete.retention')[0].title | Should -Match ([regex]::Escape('(retention 2147483646 days, baseline minimum 2147483647 days)') + '\z')
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }
}

Describe 'vault-soft-delete: the real libraries (the real answer of Get-VaultFacts, the real findings, the real artifact schema)' {

    BeforeAll {
        # The Backup vault is Off (it lies in West US, outside Australia East, West Central US and East Asia, so its soft delete is in a preview region); the observed Recovery Services vault is as
        # the reader fixtures give it (soft delete on, 14 days).
        $script:RealFacts = New-VaultSecurityRealFacts -BackupChange @{ 'properties.securitySettings.softDeleteSettings.state' = 'Off' }
        $script:RealNoVault = New-VaultSecurityRealFacts -NoVault
    }

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reads the real answer: a Backup vault in a preview region that is Off gives medium, and the observed vault that is On gives low' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealFacts)
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 2
        $finding = Get-Finding -Run $run -Check 'vault-soft-delete.state'
        $finding.Count | Should -Be 2
        @($finding | Where-Object { $_.resourceRef -cmatch '/backupVaults/bv-main\z' })[0].severity | Should -BeExactly 'medium'
        @($finding | Where-Object { $_.resourceRef -cmatch '/vaults/rsv-main\z' })[0].severity | Should -BeExactly 'low'
        $VaultTest.FindingCall[0].Preview | Should -BeTrue
        $VaultTest.FindingCall[1].Preview | Should -BeFalse
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
    }

    It 'writes an artifact that the real schema accepts: <Case>' -ForEach @(
        @{ Case = 'a complete result'; Kind = 'complete' }
        @{ Case = 'a partial result (a vault whose read was denied)'; Kind = 'partial' }
        @{ Case = 'an unavailable result (no vault in the subscription)'; Kind = 'unavailable' }
    ) {
        $answer = Copy-VaultSecurityValue -Value $(if ($Kind -ceq 'unavailable') { $script:RealNoVault } else { $script:RealFacts })
        if ($Kind -ceq 'partial') { $answer.vaults[0].readErrors = [object[]]@('rbac') }
        $run = Invoke-Case -Facts $answer
        $run.Result.coverage.state | Should -BeExactly $Kind
        $run.File | Should -Contain 'posture/vault-soft-delete.json'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'compares the registry as data with the shipped baseline for the checks of this module, and the setting of the minimum that the module defaults to' {
        @(Get-VaultSecurityRegistryDifference -Check 'vault-soft-delete.state', 'vault-soft-delete.retention') | Should -BeNullOrEmpty
    }

    It 'does not write a member of a fact that the closed schema does not list, and the artifact stays valid' {
        $answer = Copy-VaultSecurityValue -Value $script:RealFacts
        Add-Member -InputObject $answer.vaults[0].facts.softDelete -NotePropertyName 'futureMember' -NotePropertyValue 'x'
        $run = Invoke-Case -Facts $answer
        $run.Artifact.vaults[0].softDelete.PSObject.Properties.Name | Should -Not -Contain 'futureMember'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }
}
