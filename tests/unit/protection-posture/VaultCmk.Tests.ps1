#Requires -Version 7.4
#Requires -Modules Pester

# the vault-cmk module (src/scripts/dr-pipeline/stage-modules/protect/vault-cmk.ps1). The block between the skeleton markers is the same text in the
# five vault security modules and is tested once, in depth, in VaultImmutability.Tests.ps1 (the last Describe of VaultImmutability.Tests.ps1 compares the copies byte for byte);
# this file tests the matrix of the check registry for the encryption key (key-choice and key-vault-protection), the two reads beyond the facts (the GET of the vault for the
# address of its key, and one Resource Graph query for the flags of the key vault) and the wiring of the module (its id, its artifact, its checks). The findings are built by
# the REAL New-PostureFinding (the kit forwards the call), the baseline is the shipped one as the real reader returns it, and one block reads the real answer of
# Get-VaultFacts and validates the artifact against the real schema.
# What it guards: a platform-managed key gives key-choice (the baseline severity) when settings.requireCustomerManagedKey of the baseline is true, and nothing otherwise (the
# shipped baseline says false); a customer-managed key whose key vault lacks soft delete
# or purge protection (or does not report them) gives key-vault-protection (the baseline severity, high); a key vault that Resource Graph does not return makes the check
# unavailable(rbac) (the vault is failed, no finding); an address that is not a key vault address, a key in a managed HSM, a failed read, the deadline and a bad answer leave
# the vault failed; the name that goes into the query is checked first; neither the address nor the name reaches a finding; an unknown value, a read error and a denied read are
# never a pass; a check that the baseline does not list is not evaluated and reads nothing.

BeforeDiscovery {
    $protection = @(
        @{ Answer = 'protected'; Found = $false; Mention = '' }
        @{ Answer = 'purge-protection-off'; Found = $true; Mention = 'soft delete on, purge protection off' }
        @{ Answer = 'purge-protection-absent'; Found = $true; Mention = 'soft delete on, purge protection not reported' }
        @{ Answer = 'soft-delete-off'; Found = $true; Mention = 'soft delete off, purge protection on' }
        @{ Answer = 'both-off'; Found = $true; Mention = 'soft delete off, purge protection off' }
    )
    $script:ProtectionCase = foreach ($kind in 'a Recovery Services vault', 'a Backup vault') {
        foreach ($row in $protection) { @{ Kind = $kind; Answer = $row.Answer; Reported = $row.Found; Mention = $row.Mention } }
    }
    $script:KeyUriValid = @(
        @{ Case = 'with a version'; Uri = 'https://kv-fixture-01.vault.azure.net/keys/key-fixture/0123456789abcdef0123456789abcdef'; Name = 'kv-fixture-01' }
        @{ Case = 'without a version'; Uri = 'https://kv-fixture-01.vault.azure.net/keys/key-fixture'; Name = 'kv-fixture-01' }
        @{ Case = 'with a host in capitals'; Uri = 'https://KV-FIXTURE-01.VAULT.AZURE.NET/keys/key-fixture'; Name = 'kv-fixture-01' }
        @{ Case = 'with a trailing slash'; Uri = 'https://kv-fixture-01.vault.azure.net/keys/key-fixture/'; Name = 'kv-fixture-01' }
        @{ Case = 'on a US government host'; Uri = 'https://kvgov01.vault.usgovcloudapi.net/keys/key-fixture'; Name = 'kvgov01' }
        @{ Case = 'with a name of three characters'; Uri = 'https://kv1.vault.azure.net/keys/k'; Name = 'kv1' }
        @{ Case = 'with a name of 24 characters'; Uri = ('https://' + ('k' * 24) + '.vault.azure.net/keys/key-fixture'); Name = ('k' * 24) }
        @{ Case = 'with a key name of 127 characters'; Uri = ('https://kv-fixture-01.vault.azure.net/keys/' + ('k' * 127)); Name = 'kv-fixture-01' }
        @{ Case = 'on a China host'; Uri = 'https://kvcn01.vault.azure.cn/keys/key-fixture'; Name = 'kvcn01' }
    )
    $script:KeyUriInvalid = @(
        @{ Case = 'a plain http address'; Uri = 'http://kv-fixture-01.vault.azure.net/keys/key-fixture' }
        @{ Case = 'a host that only ends like a key vault host'; Uri = 'https://kv-fixture-01.vault.azure.net.evil.example/keys/key-fixture' }
        @{ Case = 'a key vault host in the path'; Uri = 'https://evil.example/kv-fixture-01.vault.azure.net/keys/key-fixture' }
        @{ Case = 'a user in the address'; Uri = 'https://user@kv-fixture-01.vault.azure.net/keys/key-fixture' }
        @{ Case = 'a name of two characters'; Uri = 'https://kv.vault.azure.net/keys/key-fixture' }
        @{ Case = 'an underscore in the name'; Uri = 'https://kv_fixture.vault.azure.net/keys/key-fixture' }
        @{ Case = 'a leading hyphen in the name'; Uri = 'https://-kvfixture.vault.azure.net/keys/key-fixture' }
        @{ Case = 'a quote in the name'; Uri = "https://kv'fixture.vault.azure.net/keys/key-fixture" }
        @{ Case = 'a query'; Uri = 'https://kv-fixture-01.vault.azure.net/keys/key-fixture?x=1' }
        @{ Case = 'a secret and not a key'; Uri = 'https://kv-fixture-01.vault.azure.net/secrets/key-fixture' }
        @{ Case = 'a version that is no 32 hex characters'; Uri = 'https://kv-fixture-01.vault.azure.net/keys/key-fixture/zz' }
        @{ Case = 'a key vault host with no key'; Uri = 'https://kv-fixture-01.vault.azure.net' }
        @{ Case = 'a key in a managed HSM'; Uri = 'https://hsm-fixture-01.managedhsm.azure.net/keys/key-fixture/0123456789abcdef0123456789abcdef' }
        @{ Case = 'an empty text'; Uri = '' }
        @{ Case = 'a number'; Uri = 5 }
        @{ Case = 'a name of 25 characters'; Uri = ('https://' + ('k' * 25) + '.vault.azure.net/keys/key-fixture') }
        @{ Case = 'a key name of 128 characters'; Uri = ('https://kv-fixture-01.vault.azure.net/keys/' + ('k' * 128)) }
        @{ Case = 'another character for a dot of the host'; Uri = 'https://kv-fixture-01Xvault.azure.net/keys/key-fixture' }
        @{ Case = 'a line feed at the end'; Uri = ("https://kv-fixture-01.vault.azure.net/keys/key-fixture`n") }
    )
    $script:KeySourceBad = @(
        @{ Case = 'Unknown'; Value = 'Unknown' }
        @{ Case = 'another letter case'; Value = 'customermanaged' }
        @{ Case = 'a trailing space'; Value = 'CustomerManaged ' }
        @{ Case = 'a zero-width space'; Value = ('PlatformManaged' + [char]0x200B) }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'a number'; Value = 5 }
    )
    $script:ThrowCase = @(
        @{ Case = 'a denied read'; Kind = 'denied'; Reason = 'rbac' }
        @{ Case = 'an unauthorized read'; Kind = 'unauthorized'; Reason = 'rbac' }
        @{ Case = 'a server error'; Kind = 'server-error'; Reason = 'engine-error' }
        @{ Case = 'a plain error'; Kind = 'plain'; Reason = 'engine-error' }
        @{ Case = 'the deadline'; Kind = 'deadline'; Reason = 'timeout' }
    )
    $script:BadFlagCase = @(
        @{ Case = 'soft delete as a text'; Rows = @([pscustomobject]@{ enableSoftDelete = 'true'; enablePurgeProtection = $true }) }
        @{ Case = 'purge protection as a number'; Rows = @([pscustomobject]@{ enableSoftDelete = $true; enablePurgeProtection = 1 }) }
        @{ Case = 'two rows'; Rows = @([pscustomobject]@{ enableSoftDelete = $true; enablePurgeProtection = $true }, [pscustomobject]@{ enableSoftDelete = $true; enablePurgeProtection = $true }) }
    )
    $script:BadVaultDocument = @(
        @{ Case = 'no properties member'; Document = [pscustomobject]@{ id = 'x' } }
        @{ Case = 'no encryption member'; Document = [pscustomobject]@{ properties = [pscustomobject]@{ provisioningState = 'Succeeded' } } }
        @{ Case = 'an encryption member with no key vault properties'; Document = [pscustomobject]@{ properties = [pscustomobject]@{ encryption = [pscustomobject]@{ infrastructureEncryption = 'Enabled' } } } }
        @{ Case = 'no key address'; Document = [pscustomobject]@{ properties = [pscustomobject]@{ encryption = [pscustomobject]@{ keyVaultProperties = [pscustomobject]@{ kekIdentity = 'x' } } } } }
        @{ Case = 'an answer that is a text'; Document = 'a text' }
    )
    $script:BadVaultIdCase = @(
        @{ Case = 'a subscription that is no guid'; Id = '/subscriptions/not-a-guid/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01' }
        @{ Case = 'a quote'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv'fixture" }
        @{ Case = 'a query'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01?x=1' }
        @{ Case = 'a trailing path'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01/backupFabrics/Azure' }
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
        foreach ($read in $script:ReadErrorCase) {
            @{ Case = 'a key source that is not understood'; Entry = $read.Entry; Reason = $read.Reason }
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
    # The artifact is closed (posture-module-artifact.schema.json), and each member of the cmk fact is one of its documented values or its documented unknown, whatever the facts library says: the key
    # source PlatformManaged, CustomerManaged or Unknown; infrastructureEncryption a boolean or null; no evidence member unless it is read or absent (it has no unknown, so it is left out). A value
    # that is not documented (another letter case, a text that is no word, an empty text, a number or a boolean where a word is, a text or a number where a boolean is) is written as the unknown and
    # the vault is a failed unit, partial(engine-error), whether or not the module reads that member for a finding. A member that is null or
    # missing is the unknown that the schema allows for infrastructureEncryption, and no evidence for the evidence; for the key source it is no word. Setup key makes the key vault of a customer-managed
    # key answer with both flags on. Written is what the artifact holds at the member; Failed is 1 when the vault is a failed unit.
    $wrongWord = @(
        @{ Label = "'Foo'"; Value = 'Foo' }
        @{ Label = 'an empty text'; Value = '' }
        @{ Label = 'a number'; Value = 5 }
        @{ Label = 'a boolean'; Value = $true }
    )
    $script:ArtifactMemberCase = @(
        foreach ($word in @('PlatformManaged', 'CustomerManaged', 'Unknown')) {
            @{ Case = "keySource $word is documented and is written as it is"; Member = 'keySource'; Setup = $(if ($word -ceq 'CustomerManaged') { 'key' } else { '' }); Change = @{ 'cmk.keySource' = $word }; Remove = @(); Written = $word; Failed = [int]($word -ceq 'Unknown') }
            @{ Case = "keySource '$($word.ToLowerInvariant())' is not the word ${word}: written Unknown"; Member = 'keySource'; Setup = ''; Change = @{ 'cmk.keySource' = $word.ToLowerInvariant() }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        foreach ($wrong in $wrongWord + @(@{ Label = 'null'; Value = $null })) {
            @{ Case = "keySource $($wrong.Label) is no word: written Unknown"; Member = 'keySource'; Setup = ''; Change = @{ 'cmk.keySource' = $wrong.Value }; Remove = @(); Written = 'Unknown'; Failed = 1 }
        }
        @{ Case = 'keySource that the fact does not carry is no word: written Unknown'; Member = 'keySource'; Setup = ''; Change = @{}; Remove = @('cmk.keySource'); Written = 'Unknown'; Failed = 1 }
        foreach ($flag in @($true, $false)) {
            @{ Case = "infrastructureEncryption $($flag.ToString().ToLowerInvariant()) is a boolean and is written as it is"; Member = 'infrastructureEncryption'; Setup = ''; Change = @{ 'cmk.infrastructureEncryption' = $flag }; Remove = @(); Written = $flag; Failed = 0 }
        }
        @{ Case = 'infrastructureEncryption null is the unknown that the schema allows: written null'; Member = 'infrastructureEncryption'; Setup = ''; Change = @{ 'cmk.infrastructureEncryption' = $null }; Remove = @(); Written = $null; Failed = 0 }
        @{ Case = 'infrastructureEncryption that the fact does not carry is null'; Member = 'infrastructureEncryption'; Setup = ''; Change = @{}; Remove = @('cmk.infrastructureEncryption'); Written = $null; Failed = 0 }
        foreach ($wrong in @(@{ Label = "the text 'true'"; Value = 'true' }, @{ Label = "the text 'Enabled'"; Value = 'Enabled' }, @{ Label = 'the number 1'; Value = 1 }, @{ Label = "the text 'yes'"; Value = 'yes' })) {
            @{ Case = "infrastructureEncryption $($wrong.Label) is no boolean: written null"; Member = 'infrastructureEncryption'; Setup = ''; Change = @{ 'cmk.infrastructureEncryption' = $wrong.Value }; Remove = @(); Written = $null; Failed = 1 }
        }
        foreach ($word in @('read', 'absent')) {
            @{ Case = "evidence $word is documented and is written as it is"; Member = 'evidence'; Setup = ''; Change = @{ 'cmk.evidence' = $word }; Remove = @(); Written = $word; Failed = 0 }
        }
        @{ Case = 'evidence null is no evidence: the member is left out'; Member = 'evidence'; Setup = ''; Change = @{ 'cmk.evidence' = $null }; Remove = @(); Written = '<omitted>'; Failed = 0 }
        @{ Case = 'evidence that the fact does not carry is left out'; Member = 'evidence'; Setup = ''; Change = @{}; Remove = @('cmk.evidence'); Written = '<omitted>'; Failed = 0 }
        foreach ($written in @('Read', 'READ', 'Absent', 'ABSENT')) {
            @{ Case = "evidence '$written' is not a documented word: the member is left out"; Member = 'evidence'; Setup = ''; Change = @{ 'cmk.evidence' = $written }; Remove = @(); Written = '<omitted>'; Failed = 1 }
        }
        foreach ($wrong in $wrongWord) {
            @{ Case = "evidence $($wrong.Label) is not a documented word: the member is left out"; Member = 'evidence'; Setup = ''; Change = @{ 'cmk.evidence' = $wrong.Value }; Remove = @(); Written = '<omitted>'; Failed = 1 }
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
    $script:Path = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'vault-cmk.ps1'
    $script:RsId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.RecoveryServices/vaults/rsv-fixture-01'
    $script:BackupId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-fixture/providers/Microsoft.DataProtection/backupVaults/bv-fixture-01'
    $script:KeyVaultQuery = "resources | where type =~ 'microsoft.keyvault/vaults' | where name =~ 'kv-fixture-01' | project enableSoftDelete = properties.enableSoftDelete, enablePurgeProtection = properties.enablePurgeProtection | take 1"

    function Invoke-Case {
        param([AllowNull()][object]$Facts = $null, [hashtable]$Option = @{}, [AllowNull()][pscustomobject]$Manifest = $null, [switch]$PassWhatIf)
        Invoke-VaultSecurityCase -Path $script:Path -Root $TestDrive -Facts $Facts -Option $Option -Manifest $Manifest -PassWhatIf:$PassWhatIf
    }

    function Get-Finding {
        param([Parameter(Mandatory)][pscustomobject]$Run, [string]$Check = '')
        , (Get-VaultSecurityFinding -Run $Run -Check $Check)
    }

    # The facts of a vault that uses a customer-managed key (a Recovery Services vault, or a Backup vault with -Backup).
    function New-Cmk {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Change = @{}, [switch]$Backup, [object[]]$ReadError = @(), [object]$KeySource = 'CustomerManaged')
        $base = @{ 'cmk.keySource' = $KeySource }
        foreach ($key in $Change.Keys) { $base[$key] = $Change[$key] }
        New-VaultSecurityFacts -Name $(if ($Backup) { 'facts-backup-vault-synthetic.json' } else { 'facts-recovery-services.json' }) -Change $base -ReadError $ReadError
    }

    # The two doors: the GET of the vault (its document, or an exception) and the Resource Graph query of the key vault (its rows, or an exception).
    function Use-KeyAnswer {
        param([AllowNull()][object]$Vault, [AllowNull()][object]$KeyVault = $null, [switch]$Backup, [switch]$Truncated)
        $id = $(if ($Backup) { $script:BackupId } else { $script:RsId })
        $VaultTest.RestRoute = @(@{ Prefix = ($id + '?api-version=2026-07-01'); Answer = $Vault })
        $VaultTest.GraphRoute = @(@{ Contains = 'microsoft.keyvault/vaults'; Rows = $KeyVault; Truncated = [bool]$Truncated })
    }

    function Get-VaultDocument {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([switch]$Backup)
        Get-VaultSecurityAnswer -Group 'vaultProperties' -Case $(if ($Backup) { 'backup-vault-key' } else { 'recovery-services-key' })
    }
}

AfterAll {
    Uninstall-PostureStubs -State $script:StubState
    Remove-VaultSecurityOwnModule -RepoRoot $script:RepoRoot -Before $script:ModulesBefore
}

Describe 'vault-cmk: the key-choice check' {

    # The baseline of these tests asks for a customer-managed key (settings.requireCustomerManagedKey is true); the shipped one does not, and the tests that say so ask for it.
    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest -Setting @{ requireCustomerManagedKey = $true } }

    It 'reports the observed Recovery Services vault, whose key is platform-managed, with the severity of the baseline, medium, and a complete read' {
        $run = Invoke-Case
        $run.Count | Should -Be 1
        $found = Get-Finding -Run $run
        $found.Count | Should -Be 1
        $found[0].id | Should -BeExactly 'vault-cmk.key-choice'
        $found[0].severity | Should -BeExactly 'medium'
        $found[0].category | Should -BeExactly 'posture'
        $found[0].resourceRef | Should -Match '/vaults/rsv-fixture-01\z'
        $found[0].remediation.Length | Should -BeGreaterThan 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 1
    }

    It 'reports a Backup vault with a platform-managed key the same way' {
        $run = Invoke-Case -Facts (New-Cmk -Backup -KeySource 'PlatformManaged')
        (Get-Finding -Run $run -Check 'vault-cmk.key-choice').Count | Should -Be 1
    }

    It 'takes the severity from the baseline and not from a number of its own' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Setting @{ requireCustomerManagedKey = $true } -Set @{ 'vault-cmk.key-choice' = @{ severity = 'critical' } }
        (Get-Finding -Run (Invoke-Case) -Check 'vault-cmk.key-choice')[0].severity | Should -BeExactly 'critical'
    }

    It 'does not ask for a customer key when the baseline does not list the check: a platform-managed key gives nothing' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-cmk.key-choice')
        $run = Invoke-Case
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'asks for a customer key only when the settings of the baseline say so: the shipped baseline, which does not, gives no finding for a platform-managed key' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline
        $VaultTest.BaselineAnswer.settings.requireCustomerManagedKey | Should -BeFalse
        $run = Invoke-Case
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 1
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'asks for a customer key when settings.requireCustomerManagedKey is <Case>, and for no other value' -ForEach @(
        @{ Case = 'true'; Value = $true; Count = 1 }
        @{ Case = 'false'; Value = $false; Count = 0 }
        @{ Case = 'the text true'; Value = 'true'; Count = 0 }
        @{ Case = 'the number 1'; Value = 1; Count = 0 }
        @{ Case = 'null'; Value = $null; Count = 0 }
    ) {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Setting @{ requireCustomerManagedKey = $Value }
        (Get-Finding -Run (Invoke-Case) -Check 'vault-cmk.key-choice').Count | Should -Be $Count
    }

    It 'does not ask for a customer key when the baseline has no such setting: <Case>' -ForEach @(
        @{ Case = 'the settings hold no such member'; Remove = 'requireCustomerManagedKey' }
        @{ Case = 'the baseline has no settings'; Remove = 'settings' }
    ) {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline
        if ($Remove -ceq 'settings') { [void]$VaultTest.BaselineAnswer.PSObject.Properties.Remove('settings') }
        else { [void]$VaultTest.BaselineAnswer.settings.PSObject.Properties.Remove($Remove) }
        $run = Invoke-Case
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'carries the evidence marker of the fact into the detail of the key-choice finding, and the library puts it in the title: <Evidence>' -ForEach @(
        @{ Evidence = 'absent' }
        @{ Evidence = 'read' }
    ) {
        $run = Invoke-Case -Facts (New-Cmk -KeySource 'PlatformManaged' -Change @{ 'cmk.evidence' = $Evidence })
        $VaultTest.FindingCall[0].Detail | Should -BeExactly "key source PlatformManaged; evidence $Evidence"
        (Get-Finding -Run $run)[0].title | Should -Match ("\(key source PlatformManaged; evidence $Evidence\)" + '\z')
    }

    It 'reports no key-choice finding for a customer-managed key' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-cmk.key-vault-protection')
        $run = Invoke-Case -Facts (New-Cmk)
        (Get-Finding -Run $run).Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'reads a baseline whose checks are held in an object as it reads one that holds them in a dictionary' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -AsObject -Setting @{ requireCustomerManagedKey = $true }
        (Get-Finding -Run (Invoke-Case) -Check 'vault-cmk.key-choice')[0].severity | Should -BeExactly 'medium'
    }

    It 'reads nothing for a platform-managed key: the facts library reads, once' {
        [void](Invoke-Case)
        $VaultTest.AzureCall.Count | Should -Be 0
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
        Should -Invoke Invoke-ScanAzGraph -Times 0 -Exactly
    }
}

Describe 'vault-cmk: the key-vault-protection check' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest -Setting @{ requireCustomerManagedKey = $true } }

    It 'judges the key vault of <Kind> with the answer <Answer>' -ForEach $script:ProtectionCase {
        $isBackup = $Kind -ceq 'a Backup vault'
        Use-KeyAnswer -Vault (Get-VaultDocument -Backup:$isBackup) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case $Answer) -Backup:$isBackup
        $run = Invoke-Case -Facts (New-Cmk -Backup:$isBackup)
        $found = Get-Finding -Run $run
        if ($Reported) {
            $found.Count | Should -Be 1
            $found[0].id | Should -BeExactly 'vault-cmk.key-vault-protection'
            $found[0].severity | Should -BeExactly 'high'
            $VaultTest.FindingCall[0].Detail | Should -BeExactly "key vault: $Mention"
        }
        else { $found.Count | Should -Be 0 }
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 1
    }

    It 'reads the vault with one GET and the key vault with one POST of a query that returns the two flags, scoped to the subscription of the vault' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected')
        [void](Invoke-Case -Facts (New-Cmk))
        $VaultTest.AzureCall.Count | Should -Be 2
        $VaultTest.AzureCall[0].Kind | Should -BeExactly 'rest'
        $VaultTest.AzureCall[0].Method | Should -BeExactly 'GET'
        $VaultTest.AzureCall[0].Uri | Should -BeExactly ($script:RsId + '?api-version=2026-07-01')
        $VaultTest.AzureCall[1].Kind | Should -BeExactly 'graph'
        $VaultTest.AzureCall[1].Method | Should -BeExactly 'POST'
        $VaultTest.AzureCall[1].Uri | Should -BeExactly '00000000-0000-0000-0000-000000000000'
        $VaultTest.AzureCall[1].Query | Should -BeExactly $script:KeyVaultQuery
    }

    It 'scopes the query to the subscription of the vault id, not to the one of the context' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected')
        $facts = New-Cmk
        $facts.vaults[0].id = $script:RsId.Replace('00000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-000000000003')
        $VaultTest.RestRoute = @(@{ Prefix = ($facts.vaults[0].id + '?api-version=2026-07-01'); Answer = (Get-VaultDocument) })
        [void](Invoke-Case -Facts $facts)
        $VaultTest.AzureCall[1].Uri | Should -BeExactly '00000000-0000-0000-0000-000000000003'
    }

    It 'asks for the name in the address of the key: <Case>' -ForEach $script:KeyUriValid {
        $document = [pscustomobject]@{ properties = [pscustomobject]@{ encryption = [pscustomobject]@{ keyVaultProperties = [pscustomobject]@{ keyUri = $Uri } } } }
        Use-KeyAnswer -Vault $document -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected')
        $run = Invoke-Case -Facts (New-Cmk)
        $VaultTest.AzureCall.Count | Should -Be 2
        $VaultTest.AzureCall[1].Query | Should -MatchExactly ([regex]::Escape("where name =~ '$Name' |"))
        $run.Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'asks for no key vault and leaves the vault failed when the address of the key is <Case>' -ForEach $script:KeyUriInvalid {
        $document = [pscustomobject]@{ properties = [pscustomobject]@{ encryption = [pscustomobject]@{ keyVaultProperties = [pscustomobject]@{ keyUri = $Uri } } } }
        Use-KeyAnswer -Vault $document -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected')
        $run = Invoke-Case -Facts (New-Cmk)
        $VaultTest.AzureCall.Count | Should -Be 1
        $VaultTest.AzureCall[0].Kind | Should -BeExactly 'rest'
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'asks for no key vault and leaves the vault failed when the vault gives <Case>' -ForEach $script:BadVaultDocument {
        Use-KeyAnswer -Vault $Document
        $run = Invoke-Case -Facts (New-Cmk)
        $VaultTest.AzureCall.Count | Should -Be 1
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'reads the key address of a Backup vault from encryptionSettings and not from encryption, and the other way round for a Recovery Services vault' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected') -Backup
        $run = Invoke-Case -Facts (New-Cmk -Backup)
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        Use-KeyAnswer -Vault (Get-VaultDocument -Backup) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected')
        $run = Invoke-Case -Facts (New-Cmk)
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
    }

    It 'does not read a Backup vault whose type is written in another letter case as a Backup vault: the type is not a documented one, so the vault is failed and nothing is read' {
        Use-KeyAnswer -Vault (Get-VaultDocument -Backup) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected') -Backup
        $facts = New-Cmk -Backup
        $facts.vaults[0].type = 'microsoft.dataprotection/backupvaults'
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $VaultTest.AzureCall.Count | Should -Be 0
        (Get-Finding -Run $run).Count | Should -Be 0
        @($run.Artifact.vaults).Count | Should -Be 0
    }

    It 'does not read a Recovery Services vault whose type is written in another letter case as a Recovery Services vault: the vault is failed and nothing is read' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected')
        $facts = New-Cmk
        $facts.vaults[0].type = 'microsoft.recoveryservices/vaults'
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $VaultTest.AzureCall.Count | Should -Be 0
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'makes the check unavailable(rbac) when Resource Graph does not return the key vault: the vault is failed and gives no finding' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'not-visible')
        $run = Invoke-Case -Facts (New-Cmk)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'rbac'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'does not pass a vault whose read of the vault fails with <Case>: failed with the reason <Reason>, and no query' -ForEach $script:ThrowCase {
        Use-KeyAnswer -Vault (New-VaultSecurityFailure -Kind $Kind) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected')
        $run = Invoke-Case -Facts (New-Cmk)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $VaultTest.AzureCall.Count | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'does not pass a vault whose query of the key vault fails with <Case>: failed with the reason <Reason>' -ForEach $script:ThrowCase {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (New-VaultSecurityFailure -Kind $Kind)
        $run = Invoke-Case -Facts (New-Cmk)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $VaultTest.AzureCall.Count | Should -Be 2
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'does not trust a truncated answer, even with a row: failed with the reason timeout' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'protected') -Truncated
        $run = Invoke-Case -Facts (New-Cmk)
        $run.Result.coverage.reason | Should -BeExactly 'timeout'
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    # The Truncated flag of the answer of a Resource Graph query is a boolean (Invoke-ScanAzGraph always writes one). A flag that is no boolean is Unknown, and an answer whose
    # flag is not known to be false may be cut, so its rows are not believed: the text true, the number 1 and the like are not read as booleans by the comparison -eq $true.
    It 'does not trust an answer whose Truncated flag is <Case>: the vault is failed with engine-error and gives no finding' -ForEach @(
        @{ Case = 'the text true'; Truncated = 'true'; Has = $true }
        @{ Case = 'the text false'; Truncated = 'false'; Has = $true }
        @{ Case = 'the text yes'; Truncated = 'yes'; Has = $true }
        @{ Case = 'the number 1'; Truncated = 1; Has = $true }
        @{ Case = 'the number 0'; Truncated = 0; Has = $true }
        @{ Case = 'null'; Truncated = $null; Has = $true }
        @{ Case = 'a missing member'; Truncated = $null; Has = $false }
    ) {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'both-off')
        $answer = [ordered]@{ Rows = (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'both-off') }
        if ($Has) { $answer['Truncated'] = $Truncated }
        $VaultTest.GraphRoute = @(@{ Contains = 'microsoft.keyvault/vaults'; Answer = [pscustomobject]$answer })
        $run = Invoke-Case -Facts (New-Cmk)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'believes the rows of an answer whose Truncated flag is the boolean false' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'both-off')
        $VaultTest.GraphRoute = @(@{ Contains = 'microsoft.keyvault/vaults'; Answer = [pscustomobject]@{ Rows = (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'both-off'); Truncated = $false } })
        $run = Invoke-Case -Facts (New-Cmk)
        $run.Result.coverage.state | Should -BeExactly 'complete'
        (Get-Finding -Run $run -Check 'vault-cmk.key-vault-protection').Count | Should -Be 1
    }

    It 'does not pass a vault whose key vault row is bad: <Case>' -ForEach $script:BadFlagCase {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault $Rows
        $run = Invoke-Case -Facts (New-Cmk)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'counts a vault whose read hits the deadline as timed out, and skips the vaults after it as timed out as well' {
        Use-KeyAnswer -Vault (New-VaultSecurityFailure -Kind 'deadline')
        $facts = New-Cmk
        $second = New-Cmk
        $second.vaults[0].id = $second.vaults[0].id.Replace('-01', '-02')
        $facts.vaults = @($facts.vaults[0], $second.vaults[0])
        $run = Invoke-Case -Facts $facts
        $run.Result.coverage.reason | Should -BeExactly 'timeout'
        $run.Result.coverage.scope.timedOut | Should -Be 2
        $VaultTest.AzureCall.Count | Should -Be 1
    }

    It 'reads nothing for a vault id that is not the strict form of a vault id: <Case>' -ForEach $script:BadVaultIdCase {
        $facts = New-Cmk
        $facts.vaults[0].id = $Id
        $run = Invoke-Case -Facts $facts
        $VaultTest.AzureCall.Count | Should -Be 0
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'reads a vault id at the limits of the strict form, and no other: <Case>' -ForEach $script:LimitIdCase {
        $facts = New-Cmk
        $facts.vaults[0].id = $Id
        $run = Invoke-Case -Facts $facts
        $VaultTest.AzureCall.Count | Should -Be $(if ($Reads) { 1 } else { 0 })
        if ($Reads) { $VaultTest.AzureCall[0].Uri | Should -BeExactly ($Id + '?api-version=2026-07-01') }
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'reads nothing when the baseline does not list the key-vault-protection check, and still reports the key choice of the other vaults' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Without @('vault-cmk.key-vault-protection')
        $run = Invoke-Case -Facts (New-Cmk)
        $VaultTest.AzureCall.Count | Should -Be 0
        $run.Result.coverage.state | Should -BeExactly 'complete'
        (Get-Finding -Run $run).Count | Should -Be 0
    }

    It 'takes the severity of key-vault-protection from the baseline' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Set @{ 'vault-cmk.key-vault-protection' = @{ severity = 'critical' } }
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'both-off')
        (Get-Finding -Run (Invoke-Case -Facts (New-Cmk)))[0].severity | Should -BeExactly 'critical'
    }

    It 'does not cap the finding of a Backup vault in a preview region of soft delete: the preview rule belongs to soft delete (a key vault without protection stays high)' {
        Use-KeyAnswer -Vault (Get-VaultDocument -Backup) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'both-off') -Backup
        $facts = New-Cmk -Backup
        $facts.vaults[0].facts.softDelete.previewRegion | Should -BeTrue
        $run = Invoke-Case -Facts $facts
        $VaultTest.FindingCall[0].Preview | Should -BeFalse
        (Get-Finding -Run $run -Check 'vault-cmk.key-vault-protection')[0].severity | Should -BeExactly 'high'
    }

    It 'holds no key address, no key vault name and no vault name in a finding or in the artifact: a link to the documentation is the only address' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'both-off')
        $run = Invoke-Case -Facts (New-Cmk)
        $text = (ConvertTo-Json -InputObject $run.Result -Depth 20) + $run.ArtifactText
        $text | Should -Not -Match '(?i)kv-fixture|key-fixture|vault\.azure\.net'
        $text | Should -Not -Match 'https?://(?!learn\.microsoft\.com/)'
    }

    It 'makes no call that is not a GET of the vault or a POST of a Resource Graph query' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'both-off')
        [void](Invoke-Case -Facts (New-Cmk))
        $VaultTest.AzureCall.Count | Should -Be 2
        @($VaultTest.AzureCall | Where-Object { -not (($_.Kind -ceq 'rest' -and $_.Method -ceq 'GET') -or ($_.Kind -ceq 'graph' -and $_.Method -ceq 'POST')) }).Count | Should -Be 0
    }
}

Describe 'vault-cmk: a value that is not understood, a read error and a denied read are never a pass' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest -Setting @{ requireCustomerManagedKey = $true } }

    It 'counts a vault whose key source is <Case> as failed, with coverage partial and no finding, and reads nothing' -ForEach $script:KeySourceBad {
        $run = Invoke-Case -Facts (New-Cmk -KeySource $Value)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $run.Result.coverage.scope.inspected | Should -Be 0
        (Get-Finding -Run $run).Count | Should -Be 0
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'counts a vault without the fact <Remove> as failed, with coverage partial' -ForEach @(@{ Remove = 'cmk' }, @{ Remove = 'cmk.keySource' }) {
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

    It 'keeps going when one vault of three fails: two are inspected and one failed' {
        $facts = New-VaultSecurityFacts -Count 3
        $facts.vaults[1].facts.cmk.keySource = 'Unknown'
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

    It 'keeps the failure of the facts and the one of the key vault read apart: the more important kind wins' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (New-VaultSecurityFailure -Kind 'server-error')
        $run = Invoke-Case -Facts (New-Cmk -ReadError @('rbac'))
        $run.Result.coverage.reason | Should -BeExactly 'rbac'
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (New-VaultSecurityFailure -Kind 'denied')
        $run = Invoke-Case -Facts (New-Cmk -ReadError @('boom'))
        $run.Result.coverage.reason | Should -BeExactly 'rbac'
    }

    It 'keeps the more important failure of a vault that has <Case> and a read error: the reason is <Reason>' -ForEach $script:MergeCase {
        $run = Invoke-Case -Facts (New-Cmk -KeySource 'Bogus' -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
    }

    It 'keeps the more important failure when the facts say <Current> and the read of the key vault fails with <Kind>: the reason is <Reason>' -ForEach $script:MergeReadCase {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault (New-VaultSecurityFailure -Kind $Kind)
        $run = Invoke-Case -Facts (New-Cmk -ReadError $Entry)
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly $Reason
        $run.Result.coverage.scope.failed + $run.Result.coverage.scope.timedOut | Should -Be 1
    }
}

Describe 'vault-cmk: the cut of maxFindings keeps the most severe finding' {

    # The baseline of these tests asks for a customer-managed key, so that a platform-managed key is a finding.
    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest -Setting @{ requireCustomerManagedKey = $true } }

    # The two doors for the vault that Set-VaultFact turned into a customer-managed key: the GET of its document and the Resource Graph query of its key vault, which has neither flag.
    BeforeAll {
        function Use-KeyVaultOfVault {
            param([Parameter(Mandatory)][string]$VaultId)
            $VaultTest.RestRoute = @(@{ Prefix = ($VaultId + '?api-version=2026-07-01'); Answer = (Get-VaultDocument) })
            $VaultTest.GraphRoute = @(@{ Contains = 'microsoft.keyvault/vaults'; Rows = (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'both-off'); Truncated = $false })
        }
    }

    It 'keeps the high finding of the last vault when maxFindings cuts to one, and the artifact holds every finding in the order of the report: severity first' {
        $facts = New-VaultSecurityFacts -Count 3
        Set-VaultFact -Vault $facts.vaults[2] -Path 'cmk.keySource' -Value 'CustomerManaged'
        Use-KeyVaultOfVault -VaultId $facts.vaults[2].id
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].severity | Should -BeExactly 'high'
        $run.Result.findings[0].id | Should -BeExactly 'vault-cmk.key-vault-protection'
        $run.Result.findings[0].resourceRef | Should -Match '/vaults/rsv-fixture-03\z'
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('high rsv-fixture-03', 'medium rsv-fixture-01', 'medium rsv-fixture-02')
        $run.Result.coverage.reason | Should -BeExactly 'vault-limit'
    }

    It 'breaks a tie of severity by the check id: the key-choice finding of the second vault comes before the key-vault-protection finding of the first' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline -Setting @{ requireCustomerManagedKey = $true } -Set @{ 'vault-cmk.key-vault-protection' = @{ severity = 'medium' } }
        $facts = New-VaultSecurityFacts -Count 2
        Set-VaultFact -Vault $facts.vaults[0] -Path 'cmk.keySource' -Value 'CustomerManaged'
        Use-KeyVaultOfVault -VaultId $facts.vaults[0].id
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 1 }
        @($run.Artifact.findings | ForEach-Object { $_.severity + ' ' + $_.id }) | Should -BeExactly @('medium vault-cmk.key-choice', 'medium vault-cmk.key-vault-protection')
        @($run.Result.findings).Count | Should -Be 1
        $run.Result.findings[0].id | Should -BeExactly 'vault-cmk.key-choice'
    }

    It 'breaks a tie of severity and check id by the vault id and not by the order in which the facts list the vaults' {
        $facts = New-VaultSecurityFacts -Count 3
        $facts.vaults = @($facts.vaults[2], $facts.vaults[0], $facts.vaults[1])
        $run = Invoke-Case -Facts $facts -Option @{ maxFindings = 2 }
        @($run.Artifact.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02', 'rsv-fixture-03')
        @($run.Result.findings | ForEach-Object { $_.resourceRef.Substring($_.resourceRef.LastIndexOf('/') + 1) }) | Should -BeExactly @('rsv-fixture-01', 'rsv-fixture-02')
    }
}

Describe 'vault-cmk: the wiring of the skeleton (the skeleton itself is tested in VaultImmutability.Tests.ps1)' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest -Setting @{ requireCustomerManagedKey = $true } }

    It 'returns one valid native result with the module id, the stage, the class and the pointer to its artifact' {
        $run = Invoke-Case
        $run.Count | Should -Be 1
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
        $run.Result.stage | Should -BeExactly 'protect'
        $run.Result.module.id | Should -BeExactly 'vault-cmk'
        $run.Result.module.class | Should -BeExactly 'protection-posture'
        $run.Result.coverage.scope.unit | Should -BeExactly 'vaults'
        $run.Result.evidence.artifactPath | Should -BeExactly 'posture/vault-cmk.json'
    }

    It 'writes the artifact, and only the artifact, with the owned fact of the vault' {
        $run = Invoke-Case
        $run.File.Count | Should -Be 1
        $run.File[0] | Should -BeExactly 'posture/vault-cmk.json'
        $run.Artifact.moduleId | Should -BeExactly 'vault-cmk'
        ($run.Artifact.vaults[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'id,type,cmk'
        $run.Artifact.vaults[0].cmk.keySource | Should -BeExactly 'PlatformManaged'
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
        $override = [pscustomobject]@{ checkId = 'vault-cmk.key-choice'; vaultId = '*'; reason = 'accepted'; approvedBy = 'owner'; approvedAtUtc = '2026-11-01T00:00:00Z'; expiresUtc = '2026-12-01T00:00:00Z' }
        $run = Invoke-Case -Option @{ overrides = @($override) }
        (Get-Finding -Run $run -Check 'vault-cmk.key-choice')[0].severity | Should -BeExactly 'info'
        @($run.Artifact.overrides).Count | Should -Be 1
    }

    It 'answers the preflight with one ok row when a vault is found, and not ok with a remediation when none is, and reads nothing beyond the facts' {
        $VaultTest.FactsAnswer = New-Cmk
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows.Count | Should -Be 1
        $rows[0].ok | Should -BeTrue
        $VaultTest.AzureCall.Count | Should -Be 0
        $VaultTest.FactsAnswer = New-VaultSecurityFailure -Kind 'denied'
        $rows = Invoke-VaultModulePreflight -Path $script:Path -Context (New-VaultSecurityContext -ArtifactsDir $TestDrive)
        $rows[0].ok | Should -BeFalse
        $rows[0].id | Should -BeExactly 'no-vaults-found'
        $rows[0].remediation.Length | Should -BeGreaterThan 0
    }
}

Describe 'vault-cmk: the reason of the coverage of the facts is one that Get-VaultFacts writes' {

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

Describe 'vault-cmk: the words of the facts are read as they are written' {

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

Describe 'vault-cmk: the type of a vault is one of the two documented types' {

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

Describe 'vault-cmk: the artifact writes a documented value or the documented unknown for each member of the fact' {

    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest }

    It '<Case>, the artifact is valid under the real schema, and the vault is judged accordingly' -ForEach $script:ArtifactMemberCase {
        if ('key' -ceq $Setup) { Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault @([pscustomobject]@{ enableSoftDelete = $true; enablePurgeProtection = $true }) }
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change $Change -Remove $Remove)
        $fact = $run.Artifact.vaults[0].cmk
        if ('<omitted>' -ceq $Written) { $fact.PSObject.Properties.Name | Should -Not -Contain $Member }
        else {
            $fact.PSObject.Properties.Name | Should -Contain $Member
            if ($null -eq $Written) { $fact.$Member | Should -BeNullOrEmpty } else { $fact.$Member | Should -BeExactly $Written }
        }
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
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'cmk' = $Value })
        $run.Artifact.vaults[0].PSObject.Properties.Name | Should -Not -Contain 'cmk'
        $run.Result.coverage.state | Should -BeExactly 'partial'
        $run.Result.coverage.reason | Should -BeExactly 'engine-error'
        $run.Result.coverage.scope.failed | Should -Be 1
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'keeps the finding of the key source of a vault whose evidence is not documented: the artifact is repaired, the finding of the words that were read stays' {
        Reset-VaultSecurityTestState -State $script:VaultTest -Setting @{ requireCustomerManagedKey = $true }
        $run = Invoke-Case -Facts (New-VaultSecurityFacts -Change @{ 'cmk.evidence' = 'Read' })
        $finding = Get-Finding -Run $run -Check 'vault-cmk.key-choice'
        $finding.Count | Should -Be 1
        $run.Artifact.vaults[0].cmk.keySource | Should -BeExactly 'PlatformManaged'
        $run.Artifact.vaults[0].cmk.PSObject.Properties.Name | Should -Not -Contain 'evidence'
        $run.Result.coverage.scope.failed | Should -Be 1
    }

    It 'holds the words and the types of the real schema for the cmk fact: the documented values of these rows are the schema''s' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'))) -Depth 30
        $fact = $schema.'$defs'.cmk
        ($fact.properties.keySource.enum -join ',') | Should -BeExactly 'PlatformManaged,CustomerManaged,Unknown'
        ($fact.properties.infrastructureEncryption.type -join ',') | Should -BeExactly 'boolean,null'
        ($fact.properties.evidence.enum -join ',') | Should -BeExactly 'read,absent'
        (@($fact.required) -join ',') | Should -BeExactly 'keySource,infrastructureEncryption'
    }
}

Describe 'vault-cmk: the detail of a finding fits the 80 characters that the title keeps' {

    # The baseline of these tests asks for a customer-managed key, so that the key-choice finding exists.
    BeforeEach { Reset-VaultSecurityTestState -State $script:VaultTest -Setting @{ requireCustomerManagedKey = $true } }

    # New-PostureFinding cuts a detail of more than 80 characters in the middle of a word. The detail of the key-choice finding is the key source, and the evidence marker of the fact joins it
    # only while the whole detail still fits (26 characters without the marker, 43 with the documented one). The detail of the key-vault-protection finding names the two flags with the
    # word on, off or not reported: the longest text is the one with neither flag reported (66 characters).
    It 'adds the evidence marker of the fact to the detail of the key-choice finding only while the whole detail fits in 80 characters: <Case>' -ForEach @(
        @{ Case = 'a marker that brings the detail to exactly 80 characters'; Marker = ('e' * 43); Carried = $true }
        @{ Case = 'a marker that brings the detail to 81 characters'; Marker = ('e' * 44); Carried = $false }
        @{ Case = 'the documented marker absent'; Marker = 'absent'; Carried = $true }
    ) {
        $run = Invoke-Case -Facts (New-Cmk -KeySource 'PlatformManaged' -Change @{ 'cmk.evidence' = $Marker })
        $expected = $(if ($Carried) { "key source PlatformManaged; evidence $Marker" } else { 'key source PlatformManaged' })
        $VaultTest.FindingCall[0].Detail | Should -BeExactly $expected
        $VaultTest.FindingCall[0].Detail.Length | Should -BeLessOrEqual 80
        (Get-Finding -Run $run -Check 'vault-cmk.key-choice')[0].title | Should -Match ([regex]::Escape("($expected)") + '\z')
    }

    It 'builds the longest detail of the key-vault-protection finding within 80 characters: a key vault that reports neither flag' {
        Use-KeyAnswer -Vault (Get-VaultDocument) -KeyVault @([pscustomobject]@{})
        $run = Invoke-Case -Facts (New-Cmk)
        $VaultTest.FindingCall[0].Detail | Should -BeExactly 'key vault: soft delete not reported, purge protection not reported'
        $VaultTest.FindingCall[0].Detail.Length | Should -Be 66
        (Get-Finding -Run $run -Check 'vault-cmk.key-vault-protection')[0].title | Should -Match ([regex]::Escape('(key vault: soft delete not reported, purge protection not reported)') + '\z')
    }
}

Describe 'vault-cmk: the real libraries (the real answer of Get-VaultFacts, the real findings, the real artifact schema)' {

    BeforeAll {
        $script:RealFacts = New-VaultSecurityRealFacts
        $script:RealCustomer = New-VaultSecurityRealFacts -RsChange @{
            'properties.encryption' = [pscustomobject]@{
                keyVaultProperties       = [pscustomobject]@{ keyUri = 'https://kv-fixture-01.vault.azure.net/keys/key-fixture/0123456789abcdef0123456789abcdef' }
                infrastructureEncryption = 'Enabled'
            }
        }
        $script:RealNoVault = New-VaultSecurityRealFacts -NoVault
        $script:RealRsId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-vaults/providers/Microsoft.RecoveryServices/vaults/rsv-main'
    }

    BeforeEach {
        Reset-VaultSecurityTestState -State $script:VaultTest -Setting @{ requireCustomerManagedKey = $true }
        $VaultTest.RestRoute = @(@{ Prefix = ($script:RealRsId + '?api-version=2026-07-01'); Answer = (Get-VaultDocument) })
        $VaultTest.GraphRoute = @(@{ Contains = 'microsoft.keyvault/vaults'; Rows = (Get-VaultSecurityAnswer -Group 'keyVault' -Case 'purge-protection-off'); Truncated = $false })
    }

    It 'compares the registry as data with the shipped baseline for the checks of this module, and the setting that asks for a customer key' {
        @(Get-VaultSecurityRegistryDifference -Check 'vault-cmk.key-choice', 'vault-cmk.key-vault-protection') | Should -BeNullOrEmpty
    }

    It 'reads the real answer of two vaults with a platform-managed key: no finding under the shipped baseline, which does not ask for a customer key' {
        $VaultTest.BaselineAnswer = New-VaultSecurityBaseline
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealFacts)
        $run.Result.coverage.state | Should -BeExactly 'complete'
        $run.Result.coverage.scope.inspected | Should -Be 2
        (Get-Finding -Run $run).Count | Should -Be 0
        $VaultTest.AzureCall.Count | Should -Be 0
    }

    It 'reads the real answer of two vaults with a platform-managed key under a baseline that asks for a customer key: one key-choice finding of medium for each, with the evidence in the detail' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealFacts)
        $found = Get-Finding -Run $run -Check 'vault-cmk.key-choice'
        $found.Count | Should -Be 2
        @($found | Where-Object { $_.severity -cne 'medium' }).Count | Should -Be 0
        @($VaultTest.FindingCall | ForEach-Object { $_.Detail }) | Should -Contain 'key source PlatformManaged; evidence read'
        @($VaultTest.FindingCall | ForEach-Object { $_.Detail }) | Should -Contain 'key source PlatformManaged; evidence absent'
    }

    It 'reads the real answer of a customer-managed key whose key vault has no purge protection: key-vault-protection of high, and neither the key address nor the name of the key vault reaches the finding or the artifact' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealCustomer)
        $found = Get-Finding -Run $run -Check 'vault-cmk.key-vault-protection'
        $found.Count | Should -Be 1
        $found[0].severity | Should -BeExactly 'high'
        $found[0].resourceRef | Should -Match '/vaults/rsv-main\z'
        $found[0].title | Should -Match '\(key vault: soft delete on, purge protection off\)\z'
        $run.ArtifactText | Should -Not -Match '(?i)kv-fixture-01|key-fixture|vault\.azure\.net|keyUri'
        $run.ArtifactText | Should -Not -Match 'https?://(?!learn\.microsoft\.com/)'
        (Test-StageModuleResult -Result $run.Result).Valid | Should -BeTrue
    }

    It 'writes an artifact that the real schema accepts: <Case>' -ForEach @(
        @{ Case = 'a complete result (a customer-managed key whose key vault has no purge protection)'; Kind = 'complete' }
        @{ Case = 'a partial result (a vault whose read was denied)'; Kind = 'partial' }
        @{ Case = 'an unavailable result (no vault in the subscription)'; Kind = 'unavailable' }
    ) {
        $answer = Copy-VaultSecurityValue -Value $(switch ($Kind) { 'unavailable' { $script:RealNoVault } 'partial' { $script:RealFacts } default { $script:RealCustomer } })
        if ($Kind -ceq 'partial') { $answer.vaults[0].readErrors = [object[]]@('rbac') }
        $run = Invoke-Case -Facts $answer
        $run.Result.coverage.state | Should -BeExactly $Kind
        $run.File | Should -Contain 'posture/vault-cmk.json'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }

    It 'holds no vault name, location, subscription, tenant or key address in the artifact: the id and the type of a vault and the fact that the module owns, evidence included' {
        $run = Invoke-Case -Facts (Copy-VaultSecurityValue -Value $script:RealCustomer)
        foreach ($entry in $run.Artifact.vaults) { ($entry.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,type,cmk' }
        $run.Artifact.vaults[1].cmk.keySource | Should -BeExactly 'CustomerManaged'
        $run.Artifact.vaults[1].cmk.evidence | Should -BeExactly 'read'
        $run.ArtifactText | Should -Not -Match '(?i)"(name|location|subscriptionId|tenantId|keyUri|keyVaultProperties)"'
    }

    It 'does not write a member of a fact that the closed schema does not list, and the artifact stays valid' {
        $answer = Copy-VaultSecurityValue -Value $script:RealFacts
        Add-Member -InputObject $answer.vaults[0].facts.cmk -NotePropertyName 'futureMember' -NotePropertyValue 'x'
        $run = Invoke-Case -Facts $answer
        $run.Artifact.vaults[0].cmk.PSObject.Properties.Name | Should -Not -Contain 'futureMember'
        $verdict = Test-VaultSecurityArtifact -Text $run.ArtifactText
        $verdict.Valid | Should -BeTrue -Because $verdict.Message
    }
}
