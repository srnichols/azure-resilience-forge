#Requires -Version 7.4
#Requires -Modules Pester

# the vault-network module (src/scripts/dr-pipeline/stage-modules/protect/vault-network.ps1). The block between the skeleton markers is the same text in
# the five vault security modules and is tested once, in depth, in VaultImmutability.Tests.ps1 (the last Describe of VaultImmutability.Tests.ps1 compares the copies byte for byte);
# this file tests the matrix of the check registry for the network (public-access and restore-path), the one read beyond the facts (a Resource Graph query that returns
# two counts of protected items) and the wiring of the module (its id, its artifact, its checks). The findings are built by the REAL New-PostureFinding (the kit
# forwards the call), the baseline is the shipped one as the real reader returns it, and one block reads the real answer of Get-VaultFacts and validates the artifact against
# the real schema.
# What it guards: public access Enabled gives public-access (the baseline severity, low); public access Disabled with no approved private endpoint gives restore-path, high (the
# variant non-vm-item of the baseline) when a protected item other than an Azure VM item is present and low (the variant vm-items-only) when only Azure VM items exist; a Backup
# vault (NotApplicable) gives nothing; the query is one POST of counts, scoped to the subscription of the vault, built only from a vault id in the strict form; a denied or failed
# read leaves the vault failed and gives no restore-path finding (never a pass); an unknown value, a read error and a denied read are never a pass; a check that the baseline does
# not list is not evaluated.

BeforeDiscovery {
    # Word: the detail that the module passes, the key of the variant in the baseline (severityByDetail), which the real New-PostureFinding puts in the title.
    $script:RestoreCase = @(
        @{ Case = 'no protected item'; Items = 'none'; Severity = 'low'; Word = 'vm-items-only' }
        @{ Case = 'only Azure VM items'; Items = 'vm-only'; Severity = 'low'; Word = 'vm-items-only' }
        @{ Case = 'only a file share item'; Items = 'files-only'; Severity = 'high'; Word = 'non-vm-item' }
        @{ Case = 'a mix of VM and other items'; Items = 'mixed'; Severity = 'high'; Word = 'non-vm-item' }
    )
    $script:BadPublicCase = @(
        @{ Case = 'Unknown'; Value = 'Unknown' }
        @{ Case = 'another letter case'; Value = 'enabled' }
        @{ Case = 'a trailing space'; Value = 'Disabled ' }
        @{ Case = 'a zero-width space'; Value = ('Enabled' + [char]0x200B) }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'a number'; Value = 5 }
    )
    $script:BadCountCase = @(
        @{ Case = 'no number'; Value = [System.DBNull]::Value }
        @{ Case = 'a text'; Value = '0' }
        @{ Case = 'a negative number'; Value = -1 }
        @{ Case = 'a fraction'; Value = 1.5 }
        @{ Case = 'a boolean'; Value = $false }
    )
    $script:BadRowsCase = @(
        @{ Case = 'no row'; Rows = @() }
        @{ Case = 'two rows'; Rows = @([pscustomobject]@{ items = 1; nonVm = 0 }, [pscustomobject]@{ items = 1; nonVm = 0 }) }
        @{ Case = 'items as a text'; Rows = @([pscustomobject]@{ items = '1'; nonVm = 0 }) }
        @{ Case = 'nonVm as a text'; Rows = @([pscustomobject]@{ items = 1; nonVm = '0' }) }
        @{ Case = 'no items member'; Rows = @([pscustomobject]@{ nonVm = 0 }) }
        @{ Case = 'no nonVm member'; Rows = @([pscustomobject]@{ items = 1 }) }
        @{ Case = 'more non-VM items than items'; Rows = @([pscustomobject]@{ items = 1; nonVm = 2 }) }
        @{ Case = 'a negative count'; Rows = @([pscustomobject]@{ items = -1; nonVm = 0 }) }
        @{ Case = 'a fractional count'; Rows = @([pscustomobject]@{ items = 1.5; nonVm = 0 }) }
        @{ Case = 'a row that is a text'; Rows = @('a row') }
    )
    $script:ThrowCase = @(
        @{ Case = 'a denied read'; Kind = 'denied'; Reason = 'rbac' }
        @{ Case = 'an unauthorized read'; Kind = 'unauthorized'; Reason = 'rbac' }
        @{ Case = 'a server error'; Kind = 'server-error'; Reason = 'engine-error' }
        @{ Case = 'a plain error'; Kind = 'plain'; Reason = 'engine-error' }
    )
    $script:BadVaultIdCase = @(
        @{ Case = 'a subscription that is no guid'; Id = '/subscriptions/not-a-guid/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01' }
        @{ Case = 'a quote that would end the text of the query'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv' | take 1 //" }
        @{ Case = 'a pipe'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv|fixture' }
        @{ Case = 'a parenthesis in the resource group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg(1)/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01' }
        @{ Case = 'a trailing path'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01/backupFabrics/Azure' }
        @{ Case = 'a leading space'; Id = ' /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01' }
        @{ Case = 'another resource type'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.Storage/storageAccounts/stfixture01' }
    )
    $script:LimitIdCase = @(
        foreach ($row in @(
                @{ Case = 'a resource group name of 90 characters'; Group = ('r' * 90); Name = 'rsv-fixture-01'; Reads = $true; End = '' }
                @{ Case = 'a resource group name of 91 characters'; Group = ('r' * 91); Name = 'rsv-fixture-01'; Reads = $false; End = '' }
                @{ Case = 'a resource group name with a dot, an underscore and a hyphen'; Group = 'rg_a.b-c'; Name = 'rsv-fixture-01'; Reads = $true; End = '' }
                @{ Case = 'a vault name of 2 characters'; Group = 'rg-fixture'; Name = 'rs'; Reads = $true; End = '' }
                @{ Case = 'a vault name of 1 character'; Group = 'rg-fixture'; Name = 'r'; Reads = $false; End = '' }
                @{ Case = 'a vault name of 50 characters'; Group = 'rg-fixture'; Name = ('v' * 50); Reads = $true; End = '' }
                @{ Case = 'a vault name of 51 characters'; Group = 'rg-fixture'; Name = ('v' * 51); Reads = $false; End = '' }
                @{ Case = 'a line feed at the end'; Group = 'rg-fixture'; Name = 'rsv-fixture-01'; Reads = $false; End = "`n" }
            )) {
            @{ Case = $row.Case; Reads = $row.Reads; Id = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/' + $row.Group + '/providers/Microsoft.RecoveryServices/vaults/' + $row.Name + $row.End) }
        }
    )
    $script:ReadErrorCase = @(
        @{ Case = 'a denied read'; Entry = @('rbac'); Reason = 'rbac' }
        @{ Case = 'a timeout'; Entry = @('timeout'); Reason = 'timeout' }
        @{ Case = 'a read error that no word names'; Entry = @('boom'); Reason = 'engine-error' }
        @{ Case = 'a denied read and a timeout (timeout wins)'; Entry = @('rbac', 'timeout'); Reason = 'timeout' }
        @{ Case = 'a timeout and a denied read (timeout wins)'; Entry = @('timeout', 'rbac'); Reason = 'timeout' }
    )
    $script:MergeCase = @(
        foreach ($unclear in @(
                @{ What = 'a public access that is not understood'; Change = @{ 'publicAccess' = 'Bogus' } }
                @{ What = 'an approved endpoint count that is not a whole number'; Change = @{ 'publicAccess' = 'Disabled'; 'privateEndpoint.approvedCount' = 1.5 } }
            )) {
            foreach ($read in $script:ReadErrorCase) {
                @{ Case = $unclear.What; Change = $unclear.Change; Entry = $read.Entry; Reason = $read.Reason }
            }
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
    # The artifact is closed (posture-module-artifact.schema.json), and every member that this module owns is one of its documented values or its documented unknown, whatever the facts library says:
    # publicAccess (a member of the vault itself) Enabled, Disabled, NotApplicable or Unknown; the privateEndpoint fact with supported a boolean or null, approvedCount a whole number of at least 0 or
    # null, and no evidence member unless it is read or absent (it has no unknown, so it is left out). A value that is not documented (another letter case, a text that is no word, an empty text, a
    # number or a boolean where a word is, a fraction, a negative number, a text or a boolean where a whole number is, a text where a boolean is) is written as the unknown and the vault is a failed
    # unit, partial(engine-error), whether or not the module reads that member for a finding (the count is read for a vault whose public access is Disabled only). A member that is null or missing is the unknown that the schema allows for supported and approvedCount, and no evidence for the evidence; for the public access it is no
    # word. Fact is the member of the vault that holds Member ('' for a member of the vault itself); Written is what the artifact holds; Failed is 1 when the vault is a failed unit.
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
        @{ Label = "a number that is written as a text ('2')"; Value = '2' }
        @{ Label = 'a boolean'; Value = $true }
        @{ Label = 'a number that no long can hold (1e30)'; Value = 1e30 }
    )
    $script:ArtifactMemberCase = @(
        foreach ($word in @('Enabled', 'Disabled', 'NotApplicable', 'Unknown')) {
            $extra = if ($word -ceq 'Disabled') { @{ 'privateEndpoint.approvedCount' = 1 } } else { @{} }
            @{ Case = "publicAccess $word is documented and is written as it is"; Fact = ''; Member = 'publicAccess'; Change = (@{ 'publicAccess' = $word } + $extra); Remove = @(); Written = $word; Failed = [int]($word -ceq 'Unknown') }
            @{ Case = "publicAccess '$($word.ToLowerInvariant())' is not the word ${word}: written Unknown"; Fact = ''; Member = 'publicAccess'; Change = @{ 'publicAccess' = $word.ToLowerInvariant() }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        foreach ($wrong in $wrongWord + @(@{ Label = 'null'; Value = $null })) {
            @{ Case = "publicAccess $($wrong.Label) is no word: written Unknown"; Fact = ''; Member = 'publicAccess'; Change = @{ 'publicAccess' = $wrong.Value }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        @{ Case = 'publicAccess that the vault does not carry is no word: written Unknown'; Fact = ''; Member = 'publicAccess'; Change = @{}; Remove = @('publicAccess'); Written = 'Unknown'; Failed = 1 }
        foreach ($flag in @($true, $false)) {
            @{ Case = "supported $($flag.ToString().ToLowerInvariant()) is a boolean and is written as it is"; Fact = 'privateEndpoint'; Member = 'supported'; Change = @{ 'privateEndpoint.supported' = $flag }; Remove = @(); Written = $flag; Failed = 0 }
        }
        @{ Case = 'supported null is the unknown that the schema allows: written null'; Fact = 'privateEndpoint'; Member = 'supported'; Change = @{ 'privateEndpoint.supported' = $null }; Remove = @(); Written = $null; Failed = 0 }
        @{ Case = 'supported that the fact does not carry is null'; Fact = 'privateEndpoint'; Member = 'supported'; Change = @{}; Remove = @('privateEndpoint.supported'); Written = $null; Failed = 0 }
        foreach ($wrong in @(@{ Label = "the text 'true'"; Value = 'true' }, @{ Label = "the text 'false'"; Value = 'false' }, @{ Label = 'the number 1'; Value = 1 }, @{ Label = "the text 'yes'"; Value = 'yes' })) {
            @{ Case = "supported $($wrong.Label) is no boolean: written null"; Fact = 'privateEndpoint'; Member = 'supported'; Change = @{ 'privateEndpoint.supported' = $wrong.Value }; Remove = @(); Written = $null; Failed = 1 }
        }
        @{ Case = 'approvedCount null is the unknown that the schema allows: written null'; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{ 'privateEndpoint.approvedCount' = $null }; Remove = @(); Written = $null; Failed = 0 }
        @{ Case = 'approvedCount that the fact does not carry is null'; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{}; Remove = @('privateEndpoint.approvedCount'); Written = $null; Failed = 0 }
        @{ Case = 'approvedCount 0 is a whole number of at least 0 and is written as it is'; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{ 'privateEndpoint.approvedCount' = 0 }; Remove = @(); Written = 0; Failed = 0 }
        @{ Case = 'approvedCount 2 is a whole number of at least 0 and is written as it is'; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{ 'privateEndpoint.approvedCount' = 2 }; Remove = @(); Written = 2; Failed = 0 }
        @{ Case = 'approvedCount 2.0 (a whole number held as a double) is written as the whole number 2'; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{ 'privateEndpoint.approvedCount' = 2.0 }; Remove = @(); Written = 2; Failed = 0 }
        @{ Case = 'approvedCount 9.1e18 (a whole number that a double holds above 2^53) is written as the integer 9100000000000000000'; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{ 'privateEndpoint.approvedCount' = 9.1e18 }; Remove = @(); Written = 9100000000000000000; Failed = 0 }
        @{ Case = 'approvedCount 9223372036854774784 (the largest double below 2^63) is a whole number that a long holds and is written as it is'; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{ 'privateEndpoint.approvedCount' = 9223372036854774784.0 }; Remove = @(); Written = 9223372036854774784; Failed = 0 }
        @{ Case = 'approvedCount 9223372036854775808 (2^63, the first number that no long holds) is no whole number that the schema holds: written null'; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{ 'privateEndpoint.approvedCount' = 9223372036854775808.0 }; Remove = @(); Written = $null; Failed = 1 }
        foreach ($wrong in $wrongCount) {
            @{ Case = "approvedCount $($wrong.Label) with public access Enabled (the count is not read) is no whole number of at least 0: written null"; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{ 'privateEndpoint.approvedCount' = $wrong.Value }; Remove = @(); Written = $null; Failed = 1 }
        }
        @{ Case = 'approvedCount 7.5 with public access Disabled (the count is read) is written null, and the vault is failed'; Fact = 'privateEndpoint'; Member = 'approvedCount'; Change = @{ 'publicAccess' = 'Disabled'; 'privateEndpoint.approvedCount' = 7.5 }; Remove = @(); Written = $null; Failed = 1 }
        foreach ($word in @('read', 'absent')) {
            @{ Case = "evidence $word is documented and is written as it is"; Fact = 'privateEndpoint'; Member = 'evidence'; Change = @{ 'privateEndpoint.evidence' = $word }; Remove = @(); Written = $word; Failed = 0 }
        }
        @{ Case = 'evidence null is no evidence: the member is left out'; Fact = 'privateEndpoint'; Member = 'evidence'; Change = @{ 'privateEndpoint.evidence' = $null }; Remove = @(); Written = '<omitted>'; Failed = 0 }
        @{ Case = 'evidence that the fact does not carry is left out'; Fact = 'privateEndpoint'; Member = 'evidence'; Change = @{}; Remove = @('privateEndpoint.evidence'); Written = '<omitted>'; Failed = 0 }
        foreach ($written in @('Read', 'READ', 'Absent', 'ABSENT')) {
            @{ Case = "evidence '$written' is not a documented word: the member is left out"; Fact = 'privateEndpoint'; Member = 'evidence'; Change = @{ 'privateEndpoint.evidence' = $written }; Remove = @(); Written = '<omitted>'; Failed = 1 }
        }
        foreach ($wrong in $wrongWord) {
            @{ Case = "evidence $($wrong.Label) is not a documented word: the member is left out"; Fact = 'privateEndpoint'; Member = 'evidence'; Change = @{ 'privateEndpoint.evidence' = $wrong.Value }; Remove = @(); Written = '<omitted>'; Failed = 1 }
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
    $script:Path = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'vault-network.ps1'
    $script:VaultId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01'

    function Invoke-Case {
        param([AllowNull()][object]$Facts = $null, [hashtable]$Option = @{}, [AllowNull()][pscustomobject]$Manifest = $null, [switch]$PassWhatIf)
        Invoke-VaultSecurityCase -Path $script:Path -Root $TestDrive -Facts $Facts -Option $Option -Manifest $Manifest -PassWhatIf:$PassWhatIf
    }

    function Get-Finding {
        param([Parameter(Mandatory)][pscustomobject]$Run, [string]$Check = '')
        , (Get-VaultSecurityFinding -Run $Run -Check $Check)
    }

    function New-Net {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Change = @{}, [string]$Name = 'facts-recovery-services.json', [object[]]$ReadError = @())
        New-VaultSecurityFacts -Name $Name -Change $Change -ReadError $ReadError
    }

    # A vault whose public access is disabled and that has no approved private endpoint: the case that needs the protected items.
    function New-Closed {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Change = @{})
        $base = @{ 'publicAccess' = 'Disabled'; 'privateEndpoint.approvedCount' = 0 }
        foreach ($key in $Change.Keys) { $base[$key] = $Change[$key] }
        New-VaultSecurityFacts -Change $base
    }

    function Use-ItemAnswer {
        param([Parameter(Mandatory)][AllowNull()][object]$Rows, [switch]$Truncated)
        $VaultTest.GraphRoute = @(@{ Contains = 'recoveryservicesresources'; Rows = $Rows; Truncated = [bool]$Truncated })
    }
}

AfterAll {
    Uninstall-PostureStubs -State $script:StubState
    Remove-VaultSecurityOwnModule -RepoRoot $script:RepoRoot -Before $script:ModulesBefore
}

Describe 'vault-network: the public-access check' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reports the observed Recovery Services vault, whose public access is enabled, with the severity of the baseline, low, and a complete read' {
        $run = Invoke-Case
        $run.Count | Should -Be 1
        $finding = Get-Finding -Run $run
        $finding.Count | Should -Be 1
        $finding[0].id | Should -BeExactly 'vault-network.public-access'
        $finding[0].severity | Should -BeExactly 'low'
        $finding[0].category | Should -BeExactly 'posture'
        $finding[0].resourceRef | Should -Match '/vaults/rsv-fixture-01\z'
        $finding[0].remediation.Length | Should -BeGreaterThan 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 1
    }

    It 'takes the severity from the baseline and not from a number of its own' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-network.public-access' = @{ severity = 'critical' } }
        (Get-Finding -Run (Invoke-Case) -Check 'vault-network.public-access')[0].severity | Should -BeExactly 'critical'
    }

    It 'reports nothing for a Backup vault, which has no public access setting, and reads nothing' {
        $run = Invoke-Case -Facts (New-Net -Name 'facts-backup-vault-synthetic.json')
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'does not evaluate a public-access check that the baseline does not list' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-network.public-access')
        $run = Invoke-Case
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'reads a baseline whose checks are held in an object as it reads one that holds them in a dictionary' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -AsObject
        (Get-Finding -Run (Invoke-Case) -Check 'vault-network.public-access')[0].severity | Should -BeExactly 'low'
    }

    It 'makes no Azure call for a vault that needs no item count: the facts library reads, once' {
        [void](Invoke-Case)
        [void](Invoke-Case -Facts (New-Net -Change @{ 'publicAccess' = 'Disabled'; 'privateEndpoint.approvedCount' = 2 }))
        $VaultTest.AzureCall.Count | Should -Be 0
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
        Should -Invoke Invoke-ScanAzGraph -Times 0 -Exactly
    }
}

Describe 'vault-network: the restore-path check' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'reports public access disabled with no approved endpoint and <Case> with the severity <Severity>' -ForEach $script:RestoreCase {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case $Items)
        $run = Invoke-Case -Facts (New-Closed)
        $finding = Get-Finding -Run $run
        $finding.Count | Should -Be 1
        $finding[0].id | Should -BeExactly 'vault-network.restore-path'
        $finding[0].severity | Should -BeExactly $Severity
        $VaultTest.FindingCall[0].Detail | Should -BeExactly $Word
        $finding[0].title | Should -Match ('\(' + $Word + '\)\z')
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 1
    }

    It 'takes the severity of the non-VM case from its variant in the baseline, and never raises the VM-only case above low' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-network.restore-path' = @{ severityByDetail = @{ 'non-vm-item' = 'critical'; 'vm-items-only' = 'critical' } } }
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        (Get-Finding -Run (Invoke-Case -Facts (New-Closed)))[0].severity | Should -BeExactly 'critical'
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'vm-only')
        (Get-Finding -Run (Invoke-Case -Facts (New-Closed)))[0].severity | Should -BeExactly 'low'
    }

    It 'takes the severity of the check for a baseline that holds no variant: the non-VM case is critical, and the VM-only case is still low' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-network.restore-path' = @{ severity = 'critical'; severityByDetail = $null } }
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        (Get-Finding -Run (Invoke-Case -Facts (New-Closed)))[0].severity | Should -BeExactly 'critical'
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'vm-only')
        (Get-Finding -Run (Invoke-Case -Facts (New-Closed)))[0].severity | Should -BeExactly 'low'
    }

    It 'never raises the VM-only case when its variant says info' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-network.restore-path' = @{ severityByDetail = @{ 'vm-items-only' = 'info' } } }
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'vm-only')
        (Get-Finding -Run (Invoke-Case -Facts (New-Closed)))[0].severity | Should -BeExactly 'info'
    }

    It 'asks once for each vault that needs it, with one POST of a query scoped to the subscription of the vault and built from the vault id' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        [void](Invoke-Case -Facts (New-Closed))
        $VaultTest.AzureCall.Count | Should -Be 1
        $call = $VaultTest.AzureCall[0]
        $call.Kind | Should -BeExactly 'graph'
        $call.Method | Should -BeExactly 'POST'
        $call.Uri | Should -BeExactly '00000000-0000-0000-0000-000000000000'
        $call.Query | Should -Match '\Arecoveryservicesresources \| where type =~ ''microsoft\.recoveryservices/vaults/backupfabrics/protectioncontainers/protecteditems'' \| where id startswith '''
        $call.Query | Should -Match ([regex]::Escape("startswith '$($script:VaultId)/'"))
        $call.Query | Should -Match "summarize items = count\(\), nonVm = countif\(tostring\(properties\.backupManagementType\) !~ 'AzureIaasVM'\)\z"
        $call.Query | Should -Not -Match '(?i)\b(project|take|extend|join|union|mv-expand|invoke|externaldata)\b'
    }

    It 'scopes the query of each of two vaults to the subscription of its own id' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'vm-only')
        $facts = New-Closed
        $second = New-Closed
        $second.vaults[0].id = $second.vaults[0].id.Replace('00000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-000000000003').Replace('-01', '-02')
        $facts.vaults = @($facts.vaults[0], $second.vaults[0])
        $run = Invoke-Case -Facts $facts
        $VaultTest.AzureCall.Count | Should -Be 2
        $VaultTest.AzureCall[0].Uri | Should -BeExactly '00000000-0000-0000-0000-000000000000'
        $VaultTest.AzureCall[1].Uri | Should -BeExactly '00000000-0000-0000-0000-000000000003'
        (Get-Finding -Run $run).Count | Should -Be 2
    }

    It 'asks for no item count when <Case>' -ForEach @(
        @{ Case = 'public access is enabled'; Change = @{ 'publicAccess' = 'Enabled'; 'privateEndpoint.approvedCount' = 0 } }
        @{ Case = 'one private endpoint is approved'; Change = @{ 'publicAccess' = 'Disabled'; 'privateEndpoint.approvedCount' = 1 } }
        @{ Case = 'many private endpoints are approved'; Change = @{ 'publicAccess' = 'Disabled'; 'privateEndpoint.approvedCount' = 7 } }
        @{ Case = 'the vault has no public access setting'; Change = @{ 'publicAccess' = 'NotApplicable'; 'privateEndpoint.approvedCount' = 0 } }
    ) {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        $run = Invoke-Case -Facts (New-Net -Change $Change)
        $VaultTest.AzureCall.Count | Should -Be 0
        (Get-Finding -Run $run -Check 'vault-network.restore-path').Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'asks for no item count when the baseline does not list the restore-path check, and still reports the public access' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-network.restore-path')
        $run = Invoke-Case -Facts (New-Closed)
        $VaultTest.AzureCall.Count | Should -Be 0
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'makes no call that is not one POST of a Resource Graph query' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'files-only')
        [void](Invoke-Case -Facts (New-Closed))
        [void](Invoke-Case -Facts (New-Closed))
        $VaultTest.AzureCall.Count | Should -Be 2
        @($VaultTest.AzureCall | Where-Object { $_.Method -cne 'POST' -or $_.Kind -cne 'graph' }).Count | Should -Be 0
    }

    It 'does not cap the finding of a vault whose soft delete is in a preview region: the preview rule belongs to soft delete (a restore path that fails for a non-VM item stays high)' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        $facts = New-Closed -Change @{ 'softDelete.previewRegion' = $true }
        $run = Invoke-Case -Facts $facts
        $VaultTest.FindingCall[0].Preview | Should -BeFalse
        (Get-Finding -Run $run -Check 'vault-network.restore-path')[0].severity | Should -BeExactly 'high'
    }

    It 'does not pass a vault whose item answer is bad: <Case>' -ForEach $script:BadRowsCase {
        Use-ItemAnswer -Rows $Rows
        $run = Invoke-Case -Facts (New-Closed)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'does not pass a vault whose item read fails with <Case>: failed with the reason <Reason>, and no restore-path finding' -ForEach $script:ThrowCase {
        $VaultTest.GraphRoute = @(@{ Contains = 'recoveryservicesresources'; Rows = (New-VaultSecurityFailure -Kind $Kind) })
        $run = Invoke-Case -Facts (New-Closed)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'counts a vault whose item read hits the deadline as timed out, and skips the vaults after it as timed out as well' {
        $VaultTest.GraphRoute = @(@{ Contains = 'recoveryservicesresources'; Rows = (New-VaultSecurityFailure -Kind 'deadline') })
        $facts = New-Closed
        $second = New-Closed
        $second.vaults[0].id = $second.vaults[0].id.Replace('-01', '-02')
        $facts.vaults = @($facts.vaults[0], $second.vaults[0])
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.reason | Should -BeExactly 'timeout'
        $run.Result.coverage.scope.timedOut | Should -Be 2
        $VaultTest.AzureCall.Count | Should -Be 1
    }

    It 'does not trust a truncated answer, even with a row: failed with the reason timeout' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'vm-only') -Truncated
        $run = Invoke-Case -Facts (New-Closed)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'timeout'
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    # The Truncated flag of the answer of a Resource Graph query is a boolean (Invoke-ScanAzGraph always writes one). A flag that is no boolean is Unknown, and an answer whose
    # flag is not known to be false may be cut, so its counts are not believed: the text true, the number 1 and the like are not read as booleans by the comparison -eq $true.
    It 'does not trust an answer whose Truncated flag is <Case>: the vault is failed with engine-error and gives no finding' -ForEach @(
        @{ Case = 'the text true'; Truncated = 'true'; Has = $true }
        @{ Case = 'the text false'; Truncated = 'false'; Has = $true }
        @{ Case = 'the text yes'; Truncated = 'yes'; Has = $true }
        @{ Case = 'the number 1'; Truncated = 1; Has = $true }
        @{ Case = 'the number 0'; Truncated = 0; Has = $true }
        @{ Case = 'null'; Truncated = $null; Has = $true }
        @{ Case = 'a missing member'; Truncated = $null; Has = $false }
    ) {
        $answer = [ordered]@{ Rows = @([pscustomobject]@{ items = 2; nonVm = 0 }) }
        if ($Has) { $answer['Truncated'] = $Truncated }
        $VaultTest.GraphRoute = @(@{ Contains = 'recoveryservicesresources'; Answer = [pscustomobject]$answer })
        $run = Invoke-Case -Facts (New-Closed)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'believes the rows of an answer whose Truncated flag is the boolean false' {
        $VaultTest.GraphRoute = @(@{ Contains = 'recoveryservicesresources'; Answer = [pscustomobject]@{ Rows = @([pscustomobject]@{ items = 2; nonVm = 0 }); Truncated = $false } })
        $run = Invoke-Case -Facts (New-Closed)
        $run.Result.coverage.state | Should -BeExactly 'complete'
        (Get-Finding -Run $run -Check 'vault-network.restore-path').Count | Should -Be 1
    }

    It 'builds no query from a vault id that is not the strict form of a vault id: <Case>' -ForEach $script:BadVaultIdCase {
        $facts = New-Closed
        $facts.vaults[0].id = $Id
        $run = Invoke-Case -Facts $facts
        $VaultTest.AzureCall.Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'reads a vault id with the segment names in another letter case as a vault id' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        $facts = New-Closed
        $facts.vaults[0].id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/rg-fixture/providers/microsoft.recoveryservices/vaults/rsv-fixture-01'
        $run = Invoke-Case -Facts $facts
        $VaultTest.AzureCall.Count | Should -Be 1
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'builds a query from a vault id at the limits of the strict form, and from no other: <Case>' -ForEach $script:LimitIdCase {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        $facts = New-Closed
        $facts.vaults[0].id = $Id
        $run = Invoke-Case -Facts $facts
        $VaultTest.AzureCall.Count | Should -Be $(if ($Reads) { 1 } else { 0 })
        if ($Reads) {
            $VaultTest.AzureCall[0].Query | Should -MatchExactly ([regex]::Escape("startswith '$Id/'"))
            $run.Result.coverage.state | Should -BeExactly 'complete'
        }
        else {
            $run.Result.coverage.state | Should -BeExactly 'partial'
            $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        }
    }
}

Describe 'vault-network: a value that is not understood, a read error and a denied read are never a pass' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'counts a vault whose public access is <Case> as failed, with coverage partial and no finding, and reads nothing' -ForEach $script:BadPublicCase {
        $run = Invoke-Case -Facts (New-Net -Change @{ 'publicAccess' = $Value })
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $run.Result.coverage.scope.inspected | Should -Be 0
        (Get-Finding -Run $run).Count | Should -Be 0
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'counts a vault without the fact <Remove> as failed, with coverage partial' -ForEach @(@{ Remove = 'publicAccess' }) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Remove @($Remove))
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'counts a vault whose approved endpoint count is <Case> as failed, with no finding and no query' -ForEach $script:BadCountCase {
        $count = $(if ($Value -is [System.DBNull]) { $null } else { $Value })
        $run = Invoke-Case -Facts (New-Net -Change @{ 'publicAccess' = 'Disabled'; 'privateEndpoint.approvedCount' = $count })
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'counts a vault without the fact privateEndpoint as failed when its public access is disabled' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'publicAccess' = 'Disabled' } -Remove @('privateEndpoint'))
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.scope.failed | Should -Be 1
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'counts a vault with <Case> as failed with the reason <Reason>, and still reports what was read' -ForEach $script:ReadErrorCase {
        $run = Invoke-Case -Facts (New-Net -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 1
    }

    It 'keeps the more important failure of a vault that has <Case> and a read error: the reason is <Reason>' -ForEach $script:MergeCase {
        $run = Invoke-Case -Facts (New-Net -Change $Change -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
    }

    It 'keeps the more important failure when the facts say <Current> and the item read fails with <Kind>: the reason is <Reason>' -ForEach $script:MergeReadCase {
        $VaultTest.GraphRoute = @(@{ Contains = 'recoveryservicesresources'; Rows = (New-VaultSecurityFailure -Kind $Kind) })
        $run = Invoke-Case -Facts (New-Net -Change @{ 'publicAccess' = 'Disabled'; 'privateEndpoint.approvedCount' = 0 } -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
        $VaultTest.AzureCall.Count | Should -Be 1
    }

    It 'keeps going when one vault of three fails: two are inspected and one failed' {
        $facts = New-VaultSecurityFacts -Count 3
        $facts.vaults[1].facts.publicAccess = 'Unknown'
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

Describe 'vault-network: the cut of maxFindings keeps the most severe finding' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'keeps the high finding of the last vault when maxFindings cuts to one, and the artifact holds every finding in the order of the report: severity first' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        $facts = New-VaultSecurityFacts -Count 3
        Set-VaultFact -Vault $facts.vaults[1] -Path 'publicAccess' -Value 'Disabled'
        Set-VaultFact -Vault $facts.vaults[1] -Path 'privateEndpoint.approvedCount' -Value 2
        Set-VaultFact -Vault $facts.vaults[2] -Path 'publicAccess' -Value 'Disabled'
        Set-VaultFact -Vault $facts.vaults[2] -Path 'privateEndpoint.approvedCount' -Value 0
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].severity | Should -BeExactly 'high'
        $run.Result.findings[0].id | Should -BeExactly 'vault-network.restore-path'
        $run.Result.findings[0].resourceRef | Should -Match '/vaults/rsv-fixture-03\z'
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('high rsv-fixture-03', 'low rsv-fixture-01')
        $run.Result.coverage.reason | Should -BeExactly 'vault-limit'
    }

    It 'breaks a tie of severity by the check id: the public-access finding of the second vault comes before the restore-path finding of the first' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'vm-only')
        $facts = New-VaultSecurityFacts -Count 2
        Set-VaultFact -Vault $facts.vaults[0] -Path 'publicAccess' -Value 'Disabled'
        Set-VaultFact -Vault $facts.vaults[0] -Path 'privateEndpoint.approvedCount' -Value 0
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.id }) | Should -BeExactly @('low vault-network.public-access', 'low vault-network.restore-path')
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].id | Should -BeExactly 'vault-network.public-access'
    }

    It 'breaks a tie of severity and check id by the vault id and not by the order in which the facts list the vaults' {
        $facts = New-VaultSecurityFacts -Count 3
        $facts.vaults = @($facts.vaults[2], $facts.vaults[0], $facts.vaults[1])
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 2 }
        @($run.Artifact.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02', 'rsv-fixture-03')
        @($run.Result.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02')
    }
}

Describe 'vault-network: the wiring of the skeleton (the skeleton itself is tested in VaultImmutability.Tests.ps1)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'returns one valid native result with the module id, the stage, the class and the pointer to its artifact' {
        $run = Invoke-Case
        $run.Count | Should -Be 1
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $run.Result.stage | Should -BeExactly 'protect'
        $run.Result.module.id | Should -BeExactly 'vault-network'
        $run.Result.module.class | Should -BeExactly 'protection-posture'
        $run.Result.coverage.scope.unit | Should -BeExactly 'vaults'
        $run.Result.evidence.artifactPath | Should -BeExactly 'posture/vault-network.json'
    }

    It 'writes the artifact, and only the artifact, with the two facts that the module owns' {
        $run = Invoke-Case
        $run.File.Count | Should -Be 1
        $run.File[0] | Should -BeExactly 'posture/vault-network.json'
        $run.Artifact.moduleId | Should -BeExactly 'vault-network'
        ($run.Artifact.vaults[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,type,publicAccess,privateEndpoint'
        $run.Artifact.vaults[0].publicAccess | Should -BeExactly 'Enabled'
        $run.Artifact.vaults[0].privateEndpoint.approvedCount | Should -Be 0
        @($run.Artifact.findings).Count | Should -Be 1
    }

    It 'holds no vault id, name, count or item name in a restore-path finding: the word of the variant only' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        $run = Invoke-Case -Facts (New-Closed)
        $VaultTest.FindingCall[0].Detail | Should -BeExactly 'non-vm-item'
        $finding = (Get-Finding -Run $run)[0]
        $finding.title | Should -Not -Match '(?i)/subscriptions/|rsv-fixture|https?://|\d'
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
        $override = [pscustomobject]@{ checkId = 'vault-network.public-access'; vaultId = '*'; reason = 'accepted'; approvedBy = 'owner'; approvedAtUtc = '2026-11-01T00:00:00Z'; expiresUtc = '2026-12-01T00:00:00Z' }
        $run = Invoke-Case -Option @{ overrides = @($override) }
        (Get-Finding -Run $run -Check 'vault-network.public-access')[0].severity | Should -BeExactly 'info'
        @($run.Artifact.overrides).Count | Should -Be 1
    }

    It 'answers the preflight with one ok row when a vault is found, and not ok with a remediation when none is, and reads no item count' {
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows.Count | Should -Be 1
        $rows[0].ok | Should -BeTrue
        $VaultTest.FactsAnswer = New-Closed
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows[0].ok | Should -BeTrue
        $VaultTest.AzureCall.Count | Should -Be 0
        $VaultTest.FactsAnswer = New-VaultSecurityFailure -Kind 'denied'
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows[0].ok | Should -BeFalse
        $rows[0].id | Should -BeExactly 'no-vaults-found'
        $rows[0].remediation.Length | Should -BeGreaterThan 0
    }
}

Describe 'vault-network: the reason of the coverage of the facts is one that Get-VaultFacts writes' {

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

Describe 'vault-network: the words of the facts are read as they are written' {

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

Describe 'vault-network: the type of a vault is one of the two documented types' {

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

Describe 'vault-network: the artifact writes a documented value or the documented unknown for each member that the module owns' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It '<Case>, the artifact is valid under the real schema, and the vault is judged accordingly' -ForEach $script:ArtifactMemberCase {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change $Change -Remove $Remove)
        $holder = $(if ($Fact.Length -gt 0) { $run.Artifact.vaults[0].$Fact } else { $run.Artifact.vaults[0] })
        if ('<omitted>' -ceq $Written) { $holder.PSObject.Properties.Name | Should -Not -Contain $Member }
        else {
            $holder.PSObject.Properties.Name | Should -Contain $Member
            if ($null -eq $Written) { $holder.$Member | Should -BeNullOrEmpty } else { $holder.$Member | Should -BeExactly $Written }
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

    It 'leaves a privateEndpoint fact that is <Case> out of the artifact, fails the vault, and the artifact stays valid' -ForEach @(
        @{ Case = 'a text'; Value = 'Foo' }
        @{ Case = 'a number'; Value = 5 }
        @{ Case = 'a boolean'; Value = $true }
    ) {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'privateEndpoint' = $Value })
        $run.Artifact.vaults[0].PSObject.Properties.Name | Should -Not -Contain 'privateEndpoint'
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1 -Because 'with public access Enabled the count of private endpoints is not read, but a fact that is no object is no documented value'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'keeps the finding of a vault whose private endpoint fact holds a value that is not documented: the artifact is repaired, the finding of the words that were read stays' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'publicAccess' = 'Enabled'; 'privateEndpoint.supported' = 'yes' })
        $finding = Get-Finding -Run $run -Check 'vault-network.public-access'
        $finding.Count | Should -Be 1
        $run.Artifact.vaults[0].publicAccess | Should -BeExactly 'Enabled'
        $run.Artifact.vaults[0].privateEndpoint.supported | Should -BeNullOrEmpty
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'leaves a privateEndpoint fact that the facts library did not give out of the artifact, and does not fail the vault for it while the count is not read' {
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Remove @('privateEndpoint'))
        $run.Artifact.vaults[0].PSObject.Properties.Name | Should -Not -Contain 'privateEndpoint'
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'holds the words and the types of the real schema for the members that the module owns: the documented values of these rows are the schema''s' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'))) -Depth 30
        ($schema.'$defs'.vault.properties.publicAccess.enum -join ',') | Should -BeExactly 'Enabled,Disabled,NotApplicable,Unknown'
        $fact = $schema.'$defs'.privateEndpoint
        ($fact.properties.supported.type -join ',') | Should -BeExactly 'boolean,null'
        ($fact.properties.approvedCount.type -join ',') | Should -BeExactly 'integer,null'
        $fact.properties.approvedCount.minimum | Should -Be 0
        ($fact.properties.evidence.enum -join ',') | Should -BeExactly 'read,absent'
        (@($fact.required) -join ',') | Should -BeExactly 'supported,approvedCount'
    }
}

Describe 'vault-network: the detail of a finding fits the 80 characters that the title keeps' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    # New-PostureFinding cuts a detail of more than 80 characters in the middle of a word. The details of this module hold no name, id or count: the public-access detail is the sentence
    # with the word Enabled (29 characters, the longest), and the restore-path detail is one of the two words of the variant (11 and 13 characters).
    It 'builds no detail longer than 29 characters: <Case>' -ForEach @(
        @{ Case = 'public access is enabled'; Kind = 'enabled'; Text = 'public network access Enabled' }
        @{ Case = 'a restore path with a non-VM item'; Kind = 'files-only'; Text = 'non-vm-item' }
        @{ Case = 'a restore path with VM items only'; Kind = 'vm-only'; Text = 'vm-items-only' }
    ) {
        if ($Kind -ceq 'enabled') { $run = Invoke-Case }
        else {
            $VaultTest.GraphRoute = @(@{ Contains = 'recoveryservicesresources'; Rows = (Get-VaultSecurityAnswer -Group 'protectedItems' -Case $Kind); Truncated = $false })
            $run = Invoke-Case -Facts (New-Closed)
        }
        $VaultTest.FindingCall.Count | Should -Be 1
        $VaultTest.FindingCall[0].Detail | Should -BeExactly $Text
        $VaultTest.FindingCall[0].Detail.Length | Should -BeLessOrEqual 29
        (Get-Finding -Run $run)[0].title | Should -Match ([regex]::Escape("($Text)") + '\z')
    }
}

Describe 'vault-network: the real libraries (the real answer of Get-VaultFacts, the real findings, the real artifact schema)' {

    BeforeAll {
        $script:RealFacts = New-VaultSecurityRealFacts
        $script:RealClosed = New-VaultSecurityRealFacts -RsChange @{ 'properties.publicNetworkAccess' = 'Disabled' }
        $script:RealNoVault = New-VaultSecurityRealFacts -NoVault
    }

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It 'compares the registry as data with the shipped baseline for the checks of this module' {
        @(Get-VaultSecurityRegistryDifference -Check 'vault-network.public-access', 'vault-network.restore-path') | Should -BeNullOrEmpty
    }

    It 'reads the real answer: the observed vault with public access enabled gives public-access of low, and the Backup vault, which has no such setting, gives nothing' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealFacts)
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 2
        $finding = Get-Finding -Run $run
        $finding.Count | Should -Be 1
        $finding[0].id | Should -BeExactly 'vault-network.public-access'
        $finding[0].severity | Should -BeExactly 'low'
        $finding[0].resourceRef | Should -Match '/vaults/rsv-main\z'
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'reads the real answer of a vault whose public access is disabled and that has no approved endpoint: restore-path of high for a protected item that is not a VM item, with the word of the variant in the title' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealClosed)
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $VaultTest.AzureCall.Count | Should -Be 1
        $finding = Get-Finding -Run $run
        $finding.Count | Should -Be 1
        $finding[0].id | Should -BeExactly 'vault-network.restore-path'
        $finding[0].severity | Should -BeExactly 'high'
        $finding[0].title | Should -Match '\(non-vm-item\)\z'
        $run.Artifact.vaults[1].privateEndpoint.evidence | Should -BeExactly 'absent'
    }

    It 'writes an artifact that the real schema accepts: <Case>' -ForEach @(
        @{ Case = 'a complete result'; Kind = 'complete' }
        @{ Case = 'a partial result (a vault whose read was denied)'; Kind = 'partial' }
        @{ Case = 'an unavailable result (no vault in the subscription)'; Kind = 'unavailable' }
    ) {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        $answer = Copy-VaultSecurityValue -Value $(switch ($Kind) { 'unavailable' { $script:RealNoVault } 'partial' { $script:RealFacts } default { $script:RealClosed } })
        if ($Kind -ceq 'partial') { $answer.vaults[0].readErrors = [object[]]@('rbac') }
        $run = Invoke-Case -Facts $answer
        $run.Result.coverage.state | Should -BeExactly $Kind
        $run.File | Should -Contain 'posture/vault-network.json'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'holds no vault name, location, subscription, tenant, item count or item name in the artifact: the id and the type of a vault and the facts that the module owns, and a link to the documentation only' {
        Use-ItemAnswer -Rows (Get-VaultSecurityAnswer -Group 'protectedItems' -Case 'mixed')
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealClosed)
        foreach ($entry in $run.Artifact.vaults) { ($entry.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,type,publicAccess,privateEndpoint' }
        $run.ArtifactText | Should -Not -Match '(?i)"(name|location|subscriptionId|tenantId|items|nonVm)"'
        $run.ArtifactText | Should -Not -Match 'https?://(?!learn\.microsoft\.com/)'
    }

    It 'does not write a member of a fact that the closed schema does not list, and the artifact stays valid' {
        $answer = Copy-VaultSecurityValue -Value $script:RealFacts
        Add-Member -InputObject $answer.vaults[1].facts.privateEndpoint -NotePropertyName 'futureMember' -NotePropertyValue 'x'
        $run = Invoke-Case -Facts $answer
        $run.Artifact.vaults[1].privateEndpoint.PSObject.Properties.Name | Should -Not -Contain 'futureMember'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }
}
