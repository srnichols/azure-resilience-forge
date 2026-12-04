#Requires -Version 7.4
#Requires -Modules Pester

# the stage module air-gap-pattern (contracts: the stage-result contract, the stage-descriptor contract and the posture report).
# What it guards, case by case:
#   - vault-isolation: a protected item (Recovery Services item or Backup vault instance) in the subscription of the vault is medium; a vault with no
#     item is not a unit; an item whose source subscription is not stated is a failed unit; the cap of Options.maxItems;
#   - guard-isolation: read from the resourceGuard facts of Get-VaultFacts (no second read of the proxy): a guard in the subscription of the vault is
#     medium, one in another subscription is ready, one inferred to be in another tenant is info, no guard has no unit, a state or an isolation that
#     the facts do not state is a failed unit and never a pass;
#   - drill-isolation: the twin subscription of the context against the subscription of the vault; with useTwinContext false nothing is read from
#     Context.Twin;
#   - evidence-immutability: the container list of the evidence storage account of Options.evidenceStorageAccountId, judged on the three booleans;
#     absent: not applicable; a list that cannot be judged is unavailable, never a pass;
#   - an inferred separate-tenant guard makes the isolation checks info;
#   - the module reads only (GET and Resource Graph query POST), carries no name or id of an item, applies Resolve-PostureOverride when
#     Options.overrides is present and writes posture/air-gap-pattern.json;
#   - the provider gate, the option checks, the preflight, the deadline and the descriptor (enabled only for forensic and the two recovery twins).
# Azure is a fake az (a global function that records every call, restored in AfterAll); the four shared functions are the stubs of
# tests/protection-posture/_common.ps1, mocked per test, so the file runs without the real libraries. The last Describe runs the module against the real library: the real
# Get-VaultFacts reads the vaults and their Resource Guard proxy lists from the fake az, the real New-PostureFinding, Resolve-PostureOverride and baseline give and judge the
# findings, and the artifact is checked against the real posture-module-artifact.schema.json and read by the real reader.
# The data is synthetic (tests/protection-posture/fixtures/air-gap and the
# helper of tests/protection-posture/fixtures/restore-readiness): the observed vault has no guard, no item and no Backup vault, so every case is made up.

BeforeDiscovery {
    # A row that leaves a key out would leave a variable unset in the test, and strict mode refuses that: every row gets every key, with an empty default.
    $script:FillRow = {
        param([object[]]$CaseList, [hashtable]$Default)
        foreach ($entry in $CaseList) { foreach ($key in $Default.Keys) { if (-not $entry.ContainsKey($key)) { $entry[$key] = $Default[$key] } } }
        $CaseList
    }
    $script:ProviderCase = @(
        @{ Label = 'azure-backup'; Provider = 'azure-backup'; Applies = $true }
        @{ Label = 'azure-site-recovery'; Provider = 'azure-site-recovery'; Applies = $false }
        @{ Label = 'mars'; Provider = 'mars'; Applies = $false }
        @{ Label = 'restic'; Provider = 'restic'; Applies = $false }
        @{ Label = 'a partner'; Provider = 'partner:litware-backup'; Applies = $false }
        @{ Label = 'azure-backup in another letter case'; Provider = 'Azure-Backup'; Applies = $false }
        @{ Label = 'azure-backup with a trailing space'; Provider = 'azure-backup '; Applies = $false }
        @{ Label = 'azure-backup with a zero-width space'; Provider = "azure-backup$([char]0x200B)"; Applies = $false }
        @{ Label = 'an empty provider'; Provider = ''; Applies = $false }
    )

    # Options that the module refuses with unavailable(customer-config), before any read.
    $script:BadOptionCase = @(
        @{ Label = 'intents as a text'; Options = @{ intents = 'cross-region' } }
        @{ Label = 'an unknown intent'; Options = @{ intents = @('cross-region', 'bogus') } }
        @{ Label = 'maxItems 0'; Options = @{ maxItems = 0 } }
        @{ Label = 'maxItems 501'; Options = @{ maxItems = 501 } }
        @{ Label = 'maxItems as a text'; Options = @{ maxItems = '7' } }
        @{ Label = 'useTwinContext as a text'; Options = @{ useTwinContext = 'true' } }
        @{ Label = 'an evidence account that is not an id'; Options = @{ evidenceStorageAccountId = 'not-an-id' } }
        @{ Label = 'an evidence account that is a number'; Options = @{ evidenceStorageAccountId = 5 } }
        @{ Label = 'an empty evidence account'; Options = @{ evidenceStorageAccountId = '' } }
        @{ Label = 'a vault id as the evidence account'; Options = @{ evidenceStorageAccountId = '/subscriptions/00000000-0000-0000-0000-00000000000e/resourceGroups/rg-posture-example/providers/Microsoft.RecoveryServices/vaults/rsv-x' } }
        @{ Label = 'an evidence account with a path below it'; Options = @{ evidenceStorageAccountId = '/subscriptions/00000000-0000-0000-0000-00000000000e/resourceGroups/rg-posture-example/providers/Microsoft.Storage/storageAccounts/stevidence001/blobServices/default' } }
        @{ Label = 'an evidence account id with a trailing slash'; Options = @{ evidenceStorageAccountId = '/subscriptions/00000000-0000-0000-0000-00000000000e/resourceGroups/rg-posture-example/providers/Microsoft.Storage/storageAccounts/stevidence001/' } }
        @{ Label = 'an evidence account with a name of two letters'; Options = @{ evidenceStorageAccountId = '/subscriptions/00000000-0000-0000-0000-00000000000e/resourceGroups/rg-posture-example/providers/Microsoft.Storage/storageAccounts/st' } }
        @{ Label = 'an evidence account id that holds a query'; Options = @{ evidenceStorageAccountId = '/subscriptions/00000000-0000-0000-0000-00000000000e/resourceGroups/rg-posture-example/providers/Microsoft.Storage/storageAccounts/stevidence001?x=1' } }
    )

    # The intent words are compared case-sensitively: each word (documented in lower case) in upper case and with a capital letter is not an intent.
    $script:BadOptionCase = @($script:BadOptionCase) + @(
        foreach ($word in @('cross-region', 'cross-subscription', 'zonal')) {
            foreach ($written in @($word.ToUpperInvariant(), ($word.Substring(0, 1).ToUpperInvariant() + $word.Substring(1)))) {
                @{ Label = "the intent written '$written' (the word is $word)"; Options = @{ intents = @($written) } }
            }
        }
    )

    # Options that the module accepts (the evidence account has cases of its own).
    $script:GoodOptionCase = @(
        @{ Label = 'maxItems 1'; Options = @{ maxItems = 1 } }
        @{ Label = 'maxItems 500'; Options = @{ maxItems = 500 } }
        @{ Label = 'all three intents (accepted, no effect)'; Options = @{ intents = @('cross-region', 'cross-subscription', 'zonal') } }
        @{ Label = 'no intents'; Options = @{ intents = @() } }
        @{ Label = 'useTwinContext false'; Options = @{ useTwinContext = $false } }
        @{ Label = 'an option that the module does not know'; Options = @{ timeoutMinutes = 15 } }
    )

    # guard-isolation, from the resourceGuard facts (useTwinContext false, so no drill unit and no item: the only unit is the guard).
    $script:GuardCase = @(
        @{ Label = 'no guard (the facts say None) has no unit'; Vault = 'rsv-guard-none'; State = 'complete'; Total = 0; Inspected = 0; Failed = 0; Finding = $false }
        @{ Label = 'the observed vault (no proxy, so no guard) has no unit'; Vault = 'rsv-lone'; State = 'complete'; Total = 0; Inspected = 0; Failed = 0; Finding = $false }
        @{ Label = 'a guard in the subscription of the vault is medium'; Vault = 'rsv-guard-same'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $true; Severity = 'medium'; Detail = '' }
        @{ Label = 'a guard in another subscription is ready'; Vault = 'rsv-guard-different'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $false }
        @{ Label = 'a guard that is inferred to be in another tenant is info'; Vault = 'rsv-guard-tenant'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $true; Severity = 'info'; Detail = 'inferred in another tenant (a subscription that the caller cannot see)' }
        @{ Label = 'a Backup vault with a guard in its subscription is medium'; Vault = 'bvault-guard-same'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $true; Severity = 'medium'; Detail = '' }
        @{ Label = 'a Backup vault with a guard in another subscription is ready'; Vault = 'bvault-guard-different'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $false }
        @{ Label = 'a Backup vault with no guard has no unit'; Vault = 'bvault-guard-none'; State = 'complete'; Total = 0; Inspected = 0; Failed = 0; Finding = $false }
        @{ Label = 'a guard state that the facts do not state (Unknown) is never a pass'; Vault = 'rsv-guard-unknown'; State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0; Failed = 1; Finding = $false }
        @{ Label = 'a guard that is Enabled with an isolation that is not stated is never a pass'; Vault = 'rsv-guard-enabled-isolation-unknown'; State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0; Failed = 1; Finding = $false }
        @{ Label = 'facts with no resourceGuard member are Unknown, never a pass'; Vault = 'rsv-no-guard-facts'; State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0; Failed = 1; Finding = $false }
        @{ Label = 'a state in another letter case (enabled) is not Enabled: Unknown, never a pass'; Vault = 'rsv-guard-state-odd'; State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0; Failed = 1; Finding = $false }
    )

    # drill-isolation: the twin subscription (Twin is the subscription of the run) against the subscription of the vault (vault, workload, twin, other).
    $script:DrillCase = @(
        @{ Label = 'a twin in the subscription of the vault is low'; Vault = 'rsv-guard-none'; Twin = 'vault'; UseTwin = $true; Finding = $true; Total = 1; Inspected = 1 }
        @{ Label = 'a twin in another subscription is ready'; Vault = 'rsv-guard-none'; Twin = 'twin'; UseTwin = $true; Finding = $false; Total = 1; Inspected = 1 }
        @{ Label = 'the same subscription with useTwinContext false is not applicable: no finding, no unit'; Vault = 'rsv-guard-none'; Twin = 'vault'; UseTwin = $false; Finding = $false; Total = 0; Inspected = 0 }
        @{ Label = 'a Backup vault in the twin subscription is low'; Vault = 'bvault-guard-none'; Twin = 'vault'; UseTwin = $true; Finding = $true; Total = 1; Inspected = 1 }
        @{ Label = 'a twin in the subscription of the workload, not of the vault, is ready'; Vault = 'rsv-guard-none'; Twin = 'workload'; UseTwin = $true; Finding = $false; Total = 1; Inspected = 1 }
    )

    # vault-isolation over the protected items of one vault without a guard (so no guard unit); Items names the subscription of each item (none: the item states none).
    $script:ItemCase = @(
        @{ Label = 'a vault with no item has nothing to isolate: no unit'; Vault = 'rsv-guard-none'; Items = @(); State = 'complete'; Total = 0; Inspected = 0; Finding = $false }
        @{ Label = 'an item in another subscription is ready'; Vault = 'rsv-guard-none'; Items = @('workload'); State = 'complete'; Total = 1; Inspected = 1; Finding = $false }
        @{ Label = 'an item in the subscription of the vault is medium'; Vault = 'rsv-guard-none'; Items = @('vault'); State = 'complete'; Total = 1; Inspected = 1; Finding = $true; Detail = '1 of 1 item(s) examined are in the subscription of the vault' }
        @{ Label = 'two of three items in the subscription of the vault are one finding with the counts'; Vault = 'rsv-guard-none'; Items = @('vault', 'workload', 'vault'); State = 'complete'; Total = 1; Inspected = 1; Finding = $true; Detail = '2 of 3 item(s) examined are in the subscription of the vault' }
        @{ Label = 'an item in the twin subscription is not an item of the vault subscription'; Vault = 'rsv-guard-none'; Items = @('twin'); State = 'complete'; Total = 1; Inspected = 1; Finding = $false }
        @{ Label = 'an instance of a Backup vault in the subscription of the vault is medium'; Vault = 'bvault-guard-none'; Items = @('vault'); State = 'complete'; Total = 1; Inspected = 1; Finding = $true; Detail = '1 of 1 item(s) examined are in the subscription of the vault' }
        @{ Label = 'an instance of a Backup vault in another subscription is ready'; Vault = 'bvault-guard-none'; Items = @('workload'); State = 'complete'; Total = 1; Inspected = 1; Finding = $false }
        @{ Label = 'an item whose source subscription is not stated is never a pass'; Vault = 'rsv-guard-none'; Items = @('none'); State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0; Failed = 1; Finding = $false }
        @{ Label = 'an item that is not stated and one in another subscription are never a pass'; Vault = 'rsv-guard-none'; Items = @('workload', 'none'); State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0; Failed = 1; Finding = $false }
        @{ Label = 'a finding is conclusive even when another item states no subscription'; Vault = 'rsv-guard-none'; Items = @('vault', 'none'); State = 'complete'; Total = 1; Inspected = 1; Finding = $true; Detail = '1 of 2 item(s) examined are in the subscription of the vault' }
        @{ Label = 'an instance that states no source is never a pass'; Vault = 'bvault-guard-none'; Items = @('none'); State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0; Failed = 1; Finding = $false }
    )

    # evidence-immutability: the list that the evidence account answers (a name of fixtures/air-gap/containers.json).
    $script:EvidenceCase = @(
        @{ Label = 'a container with an immutability policy is ready'; List = 'policy-only'; Finding = $false }
        @{ Label = 'a container with a legal hold is ready'; List = 'legal-hold-only'; Finding = $false }
        @{ Label = 'a container with version-level immutability is ready'; List = 'versioning-only'; Finding = $false }
        @{ Label = 'a list whose first page has a protected container is conclusive even with a continuation'; List = 'continued-protected'; Finding = $false }
        @{ Label = 'a protected container is enough even when another container states no boolean'; List = 'protected-and-unknown'; Finding = $false }
        @{ Label = 'containers with none of the three is medium'; List = 'none-protected'; Finding = $true; Detail = 'none of 2 container(s) has a policy, versioning or legal hold' }
        @{ Label = 'an account with no container is medium'; List = 'empty'; Finding = $true; Detail = 'the account holds no container' }
        @{ Label = 'a deleted container does not count, even with a policy'; List = 'deleted-protected'; Finding = $true; Detail = 'none of 1 container(s) has a policy, versioning or legal hold' }
        @{ Label = 'a protected container is enough even when another container states a deleted flag that is not a boolean'; List = 'deleted-text-and-protected'; Finding = $false }
    )

    # evidence-immutability: an answer that cannot be judged is a failed unit, never a pass.
    $script:EvidenceFailureCase = @(
        @{ Label = 'a list with a continuation and no protected container on its first page'; List = 'continued-none'; Reason = 'engine-error' }
        @{ Label = 'a container that does not state a boolean, with no protected container'; List = 'boolean-absent'; Reason = 'engine-error' }
        @{ Label = 'a boolean that is a text'; List = 'boolean-text'; Reason = 'engine-error' }
        @{ Label = 'a protection flag that is the text true, which is not a boolean'; List = 'boolean-text-true'; Reason = 'engine-error' }
        @{ Label = 'a protection flag that is the number 1, which is not a boolean'; List = 'boolean-number'; Reason = 'engine-error' }
        @{ Label = 'a deleted flag that is the text true, which is not a boolean: the container might be deleted'; List = 'deleted-text-true'; Reason = 'engine-error' }
        @{ Label = 'a deleted flag that is the text false, which is not a boolean: the container might be deleted'; List = 'deleted-text-false'; Reason = 'engine-error' }
        @{ Label = 'a deleted flag that is the text yes, which is not a boolean: the container might be deleted'; List = 'deleted-text-yes'; Reason = 'engine-error' }
        @{ Label = 'a deleted flag that is the number 1, which is not a boolean: the container might be deleted'; List = 'deleted-number-one'; Reason = 'engine-error' }
        @{ Label = 'a deleted flag that is the number 0, which is not a boolean: the container might be deleted'; List = 'deleted-number-zero'; Reason = 'engine-error' }
        @{ Label = 'a container that does not state a deleted flag: it might be deleted'; List = 'deleted-absent'; Reason = 'engine-error' }
        @{ Label = 'an answer with no value member'; List = 'no-value'; Reason = 'engine-error' }
        @{ Label = 'an answer whose value is not a list'; List = 'value-text'; Reason = 'engine-error' }
        @{ Label = 'a denied read (403)'; List = 'forbidden'; Reason = 'rbac' }
        @{ Label = 'an account that does not exist (404)'; List = 'not-found'; Reason = 'customer-config' }
        @{ Label = 'a server error (500)'; List = 'server-error'; Reason = 'engine-error' }
        @{ Label = 'an answer that is not JSON'; List = 'not-json'; Reason = 'engine-error' }
    )

    # The guard words (Get-GuardOutcome): the state words None and Enabled and the three isolation words (same-subscription, different-subscription, different-tenant-inferred)
    # are compared case-sensitively. A word in another spelling is not that word, so the guard is Unknown and its unit is failed: never no guard (which has no unit), never a
    # guard that is ready and never a finding. Each row is the resourceGuard fact of a vault and the outcome that the module shows (the guard is the only unit: useTwinContext
    # false and no item). A wrong spelling of a state word is written in lower case and in upper case, a wrong spelling of an isolation word (documented in lower case) in
    # upper case and with a capital letter; the control rows write the words as documented.
    $script:GuardWordCase = @(
        @{ Label = 'the documented state None has no unit'; StateWord = 'None'; IsolationWord = 'unknown'; Expect = 'NoUnit' }
        @{ Label = 'the documented words Enabled and same-subscription give the finding'; StateWord = 'Enabled'; IsolationWord = 'same-subscription'; Expect = 'Same' }
        @{ Label = 'the documented words Enabled and different-subscription are ready'; StateWord = 'Enabled'; IsolationWord = 'different-subscription'; Expect = 'Ready' }
        @{ Label = 'the documented words Enabled and different-tenant-inferred give the info finding'; StateWord = 'Enabled'; IsolationWord = 'different-tenant-inferred'; Expect = 'Tenant' }
        foreach ($written in @('none', 'NONE')) {
            @{ Label = "the state written '$written' is not the word None: the guard is Unknown, a failed unit"; StateWord = $written; IsolationWord = 'unknown'; Expect = 'Unknown' }
        }
        foreach ($written in @('enabled', 'ENABLED')) {
            @{ Label = "the state written '$written' is not the word Enabled: the guard is Unknown, a failed unit"; StateWord = $written; IsolationWord = 'same-subscription'; Expect = 'Unknown' }
        }
        foreach ($word in @('same-subscription', 'different-subscription', 'different-tenant-inferred')) {
            foreach ($written in @($word.ToUpperInvariant(), ($word.Substring(0, 1).ToUpperInvariant() + $word.Substring(1)))) {
                @{ Label = "the isolation written '$written' is not the word $word : the guard is Unknown, a failed unit"; StateWord = 'Enabled'; IsolationWord = $written; Expect = 'Unknown' }
            }
        }
    )

    # The read errors of one vault (Get-VaultFacts writes the tokens rbac, timeout and engine-error) and the reason that the module gives: the first of timeout, rbac and
    # engine-error whatever the order of the entries (a timeout means that the run did not finish reading, so everything else is uncertain). A unit whose vault
    # timed out is timed out, not failed.
    $script:ReadErrorOrderCase = @(
        @{ Label = 'timeout'; ReadErrors = @('timeout'); Reason = 'timeout' }
        @{ Label = 'rbac and timeout'; ReadErrors = @('rbac', 'timeout'); Reason = 'timeout' }
        @{ Label = 'timeout and rbac'; ReadErrors = @('timeout', 'rbac'); Reason = 'timeout' }
        @{ Label = 'engine-error, rbac and timeout'; ReadErrors = @('engine-error', 'rbac', 'timeout'); Reason = 'timeout' }
        @{ Label = 'rbac'; ReadErrors = @('rbac'); Reason = 'rbac' }
        @{ Label = 'engine-error and rbac'; ReadErrors = @('engine-error', 'rbac'); Reason = 'rbac' }
        @{ Label = 'rbac and engine-error'; ReadErrors = @('rbac', 'engine-error'); Reason = 'rbac' }
        @{ Label = 'engine-error'; ReadErrors = @('engine-error'); Reason = 'engine-error' }
        @{ Label = 'a token that is no word of the facts'; ReadErrors = @('something-else'); Reason = 'engine-error' }
    )

    # The reasons that Get-VaultFacts writes in its coverage: timeout, rbac, engine-error and vault-limit for a partial one; rbac, timeout, engine-error and no-vaults-found for an
    # unavailable one. The module takes a reason that it knows; a reason in another spelling, or any other word, is engine-error, so that a partial coverage is never complete.
    $script:FactsReasonCase = @(
        foreach ($word in @('timeout', 'rbac', 'engine-error', 'vault-limit')) { @{ Label = "a partial coverage with the reason $word keeps it"; CoverageState = 'partial'; ReasonWord = $word; Expect = $word } }
        foreach ($word in @('rbac', 'timeout', 'engine-error', 'no-vaults-found')) { @{ Label = "an unavailable coverage with the reason $word keeps it"; CoverageState = 'unavailable'; ReasonWord = $word; Expect = $word } }
        foreach ($coverageState in @('partial', 'unavailable')) {
            $known = if ($coverageState -ceq 'partial') { @('timeout', 'rbac', 'engine-error', 'vault-limit') } else { @('rbac', 'timeout', 'engine-error', 'no-vaults-found') }
            foreach ($word in $known) {
                foreach ($written in @($word.ToUpperInvariant(), ($word.Substring(0, 1).ToUpperInvariant() + $word.Substring(1)))) {
                    @{ Label = "a $coverageState coverage with the reason written '$written' is not the reason $word : engine-error"; CoverageState = $coverageState; ReasonWord = $written; Expect = 'engine-error' }
                }
            }
            @{ Label = "a $coverageState coverage with a reason that is no reason of the facts is engine-error"; CoverageState = $coverageState; ReasonWord = 'weird'; Expect = 'engine-error' }
        }
        foreach ($coverageState in @('partial', 'unavailable')) {
            $known = if ($coverageState -ceq 'partial') { @('timeout', 'rbac', 'engine-error', 'vault-limit') } else { @('rbac', 'timeout', 'engine-error', 'no-vaults-found') }
            foreach ($word in $known) {
                # -ceq and -ccontains compare by culture rules, under which these two characters are ignorable: the reason is compared ordinally, so neither is the word.
                foreach ($invisible in @([char]0x200B, [char]0x00AD)) {
                    @{ Label = "a $coverageState coverage with the reason $word written with U+$('{0:X4}' -f [int]$invisible) inside it is not that reason: engine-error"; CoverageState = $coverageState; ReasonWord = ($word.Substring(0, 2) + $invisible + $word.Substring(2)); Expect = 'engine-error' }
                }
            }
        }
        @{ Label = 'a partial coverage with the reason of an unavailable one (no-vaults-found) is engine-error'; CoverageState = 'partial'; ReasonWord = 'no-vaults-found'; Expect = 'engine-error' }
        @{ Label = 'an unavailable coverage with the reason of a partial one (vault-limit) is engine-error'; CoverageState = 'unavailable'; ReasonWord = 'vault-limit'; Expect = 'engine-error' }
    )

    # A coverage whose state is none of the three words that Get-VaultFacts writes (complete, partial, unavailable), compared ordinally: the group rule ends the module
    # as unavailable(engine-error) with no read after the facts. A row never holds a null: the null cases are in the test of their own.
    $script:UnknownStateCase = @(
        @{ Label = 'no state member'; Coverage = [pscustomobject]@{} }
        @{ Label = 'a state that is no word of the facts (bogus)'; Coverage = [pscustomobject]@{ state = 'bogus' } }
        @{ Label = 'the state COMPLETE (another letter case)'; Coverage = [pscustomobject]@{ state = 'COMPLETE' } }
        @{ Label = 'the state Complete (another letter case)'; Coverage = [pscustomobject]@{ state = 'Complete' } }
        @{ Label = 'the state Partial (another letter case)'; Coverage = [pscustomobject]@{ state = 'Partial'; reason = 'vault-limit' } }
        @{ Label = 'the state UNAVAILABLE (another letter case)'; Coverage = [pscustomobject]@{ state = 'UNAVAILABLE'; reason = 'no-vaults-found' } }
        @{ Label = 'an empty state'; Coverage = [pscustomobject]@{ state = '' } }
        @{ Label = 'the state complete with a trailing space'; Coverage = [pscustomobject]@{ state = 'complete ' } }
        @{ Label = 'the state complete with a zero-width space inside'; Coverage = [pscustomobject]@{ state = "comp$([char]0x200B)lete" } }
        @{ Label = 'the state complete with a soft hyphen inside'; Coverage = [pscustomobject]@{ state = "comp$([char]0x00AD)lete" } }
        @{ Label = 'a state that is the number 1'; Coverage = [pscustomobject]@{ state = 1 } }
        @{ Label = 'a state that is the boolean true'; Coverage = [pscustomobject]@{ state = $true } }
        @{ Label = 'a state that is a list that holds complete'; Coverage = [pscustomobject]@{ state = @('complete') } }
        @{ Label = 'an unknown state beside a reason of the facts (rbac): the reason is not kept'; Coverage = [pscustomobject]@{ state = 'bogus'; reason = 'rbac' } }
    )

    # The type of a vault is one of two words, the type of a Recovery Services vault and the type of a Backup vault, and it is compared ordinally like every service word: another
    # letter case, a text that is no type, an empty text and a type that is missing make the vault Unknown, so its units are failed (engine-error), and the artifact leaves the vault
    # out (its schema lists the two types). A vault of a documented type is judged as before.
    $script:VaultTypeCase = @(
        @{ Label = 'a Recovery Services vault, written as documented, is judged'; VaultName = 'rsv-guard-same'; TypeWord = 'Microsoft.RecoveryServices/vaults'; Judged = $true }
        @{ Label = 'a Backup vault, written as documented, is judged'; VaultName = 'bvault-guard-same'; TypeWord = 'Microsoft.DataProtection/backupVaults'; Judged = $true }
        foreach ($written in @('microsoft.recoveryservices/vaults', 'MICROSOFT.RECOVERYSERVICES/VAULTS', 'microsoft.dataprotection/backupvaults', 'MICROSOFT.DATAPROTECTION/BACKUPVAULTS')) {
            @{ Label = "a vault of the type written '$written' is not a documented type: Unknown, a failed unit"; VaultName = 'rsv-guard-same'; TypeWord = $written; Judged = $false }
        }
        @{ Label = 'a vault of the type Foo is Unknown, a failed unit'; VaultName = 'rsv-guard-same'; TypeWord = 'Foo'; Judged = $false }
        @{ Label = 'a vault of an empty type is Unknown, a failed unit'; VaultName = 'rsv-guard-same'; TypeWord = ''; Judged = $false }
        @{ Label = 'a vault that carries no type is Unknown, a failed unit'; VaultName = 'rsv-guard-same'; TypeWord = '<missing>'; Judged = $false }
    )

    # The Truncated flag of the answer of Invoke-ScanAzGraph is a boolean: the wrapper always writes one. A value that is no boolean is Unknown: the read of the
    # items is a failed unit with engine-error, whatever the text or the number says; a true boolean keeps its meaning (the answer is cut) and a false one says that it is whole.
    $script:TruncatedFlagCase = @(
        @{ Case = 'the boolean true'; Has = $true; Flag = $true; Kind = 'cut' }
        @{ Case = 'the boolean false'; Has = $true; Flag = $false; Kind = 'whole' }
        @{ Case = 'the text true'; Has = $true; Flag = 'true'; Kind = 'unknown' }
        @{ Case = 'the text false'; Has = $true; Flag = 'false'; Kind = 'unknown' }
        @{ Case = 'the text True'; Has = $true; Flag = 'True'; Kind = 'unknown' }
        @{ Case = 'the number 1'; Has = $true; Flag = 1; Kind = 'unknown' }
        @{ Case = 'the number 0'; Has = $true; Flag = 0; Kind = 'unknown' }
        @{ Case = 'null'; Has = $true; Flag = $null; Kind = 'unknown' }
        @{ Case = 'a missing member'; Has = $false; Flag = $false; Kind = 'unknown' }
    )

    $script:GuardCase = & $script:FillRow $script:GuardCase @{ Reason = ''; Severity = ''; Detail = '' }
    $script:ItemCase = & $script:FillRow $script:ItemCase @{ Reason = ''; Detail = ''; Failed = 0 }
    $script:EvidenceCase = & $script:FillRow $script:EvidenceCase @{ Detail = '' }

    # The guard rows that the real Get-VaultFacts can produce from a proxy list (a guard state that is Unknown, or written in another spelling, is not something that it reads: it
    # maps a word without regard to case and a read that fails is a read error), and the results that the artifact is written for, against the real schema.
    $script:RealGuardCase = @(
        @{ Label = 'no guard (an empty proxy list) has no unit'; Vault = 'rsv-guard-none'; State = 'complete'; Total = 0; Inspected = 0; Failed = 0; Finding = $false }
        @{ Label = 'the observed vault (no proxy, so no guard) has no unit'; Vault = 'rsv-lone'; State = 'complete'; Total = 0; Inspected = 0; Failed = 0; Finding = $false }
        @{ Label = 'a guard in the subscription of the vault is medium'; Vault = 'rsv-guard-same'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $true; Severity = 'medium'; Detail = '' }
        @{ Label = 'a guard in another subscription of the caller is ready'; Vault = 'rsv-guard-different'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $false }
        @{ Label = 'a guard in a subscription that the caller cannot list is inferred to be in another tenant: info'; Vault = 'rsv-guard-tenant'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $true; Severity = 'info'; Detail = 'inferred in another tenant (a subscription that the caller cannot see)' }
        @{ Label = 'a Backup vault with a guard in its subscription is medium'; Vault = 'bvault-guard-same'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $true; Severity = 'medium'; Detail = '' }
        @{ Label = 'a Backup vault with a guard in another subscription is ready'; Vault = 'bvault-guard-different'; State = 'complete'; Total = 1; Inspected = 1; Failed = 0; Finding = $false }
        @{ Label = 'a Backup vault with no guard has no unit'; Vault = 'bvault-guard-none'; State = 'complete'; Total = 0; Inspected = 0; Failed = 0; Finding = $false }
        @{ Label = 'a proxy that names no guard (Enabled with an isolation that is not stated) is never a pass'; Vault = 'rsv-guard-enabled-isolation-unknown'; State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0; Failed = 1; Finding = $false }
    )
    $script:RealGuardCase = & $script:FillRow $script:RealGuardCase @{ Reason = ''; Severity = ''; Detail = '' }
    $script:RealArtifactCase = @(
        @{ Label = 'a complete result'; Kind = 'complete' }
        @{ Label = 'a partial result'; Kind = 'partial' }
        @{ Label = 'an unavailable result'; Kind = 'unavailable' }
        @{ Label = 'a not-applicable result'; Kind = 'not-applicable' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'air-gap-pattern.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'air-gap-pattern.json'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'air-gap'
    $script:SupportRoot = Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'restore-readiness'
    $script:ModuleId = 'air-gap-pattern'

    # What one Pester process may hold from the other files: the repository modules that are loaded before this file loads anything stay, and only the ones
    # that this file adds go in AfterAll (the way tests/unit/stage-framework/StageModuleContract.Tests.ps1 does it).
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:SupportRoot 'PostureTestSupport.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'protection-posture' '_common.ps1')
    Import-Module (Join-Path $script:LibRoot 'ScanJson.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanQuery.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageOrchestrator.psm1')

    $script:Sub = Get-PostureTestSubscription
    $script:VaultRow = @{}
    foreach ($row in @((Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'vaults.json') -Raw | ConvertFrom-Json).vaults)) { $script:VaultRow[[string]$row.name] = $row }
    $script:ContainerList = (Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'containers.json') -Raw | ConvertFrom-Json).lists
    $script:InstanceRowText = (Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'instance-row.json') -Raw)
    $script:ItemRowText = (Get-Content -LiteralPath (Join-Path $script:SupportRoot 'item-row.json') -Raw)
    $script:Baseline = Get-PostureTestBaseline
    $script:ArtifactSchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'))
    $script:AccountId = New-PostureTestResourceId -Kind storage -Name 'stevidence001' -Subscription $script:Sub['other']

    # The four shared functions: the stubs where no real function is loaded; Mock replaces them in each test.
    $script:Stubs = Install-PostureStubs

    # The world of one test: the vaults that Get-VaultFacts returns and what the fake az answers. It is one hashtable, and the mocks and the handler below close over
    # it: code that runs inside the module (a mock body, the fake az) cannot read a $script: variable of this file, because the script scope of a script that is
    # called with & is the script scope that such code finds first.
    $script:World = @{
        Vaults            = [System.Collections.Generic.List[object]]::new()
        FactsCoverage     = [pscustomobject]@{ state = 'complete' }
        ArgReply          = @{}
        ContainerReply    = @{}
        OnGraph           = $null
        Baseline          = $script:Baseline
        # What the real Get-VaultFacts reads, for the Describe that runs the module against the real library (the doubles never read them).
        RealRouter        = $null
        VaultRow          = [System.Collections.Generic.List[object]]::new()
        VaultListReply    = $null
        ProxyReply        = @{}
        SubscriptionReply = $null
    }
    $world = $script:World
    $script:Context = $null
    $script:ReasonsSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $script:Az = @{
        Calls      = [System.Collections.Generic.List[object]]::new()
        Violations = [System.Collections.Generic.List[string]]::new()
        Unanswered = [System.Collections.Generic.List[string]]::new()
        Handler    = $null
    }
    $script:Az.Handler = ({
            param($call)
            if ($null -ne $world.RealRouter) {
                $routed = & $world.RealRouter $call
                if ($null -ne $routed) { return $routed }
            }
            $graphUrl = 'https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01'
            if ([string]::Equals($call.Method, 'POST', [System.StringComparison]::Ordinal) -and [string]::Equals($call.Url, $graphUrl, [System.StringComparison]::Ordinal)) {
                $query = [string](ConvertFrom-Json -InputObject $call.Body).query
                foreach ($key in $world.ArgReply.Keys) {
                    if ($query.IndexOf($key + '/', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                        if ($null -ne $world.OnGraph) { & $world.OnGraph }
                        return $world.ArgReply[$key]
                    }
                }
                return $null
            }
            if ([string]::Equals($call.Method, 'GET', [System.StringComparison]::Ordinal)) {
                $match = [regex]::Match($call.Url, '\Ahttps://management\.azure\.com(?<account>/subscriptions/[^?]+)/blobServices/default/containers\?api-version=2025-01-01\z')
                if ($match.Success -and $world.ContainerReply.ContainsKey($match.Groups['account'].Value)) { return $world.ContainerReply[$match.Groups['account'].Value] }
            }
            $null
        }.GetNewClosure())
    $script:HandlerMain = $script:Az.Handler
    $script:AzSaved = Install-PostureFakeAz -State $script:Az

    function Get-TestVault {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Name, [string[]]$ReadError = @(), [string]$SubscriptionName)
        $arguments = @{ Row = $script:VaultRow[$Name]; ReadError = $ReadError }
        if ($PSBoundParameters.ContainsKey('SubscriptionName')) { $arguments['SubscriptionName'] = $SubscriptionName }
        ConvertTo-PostureTestVault @arguments
    }

    # The reply for a container list: a name of containers.json, or one of the failures.
    function Get-ContainerReply {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$List)
        switch -CaseSensitive ($List) {
            'forbidden' { return (New-PostureFailReply -Phrase 'Forbidden' -Code 'AuthorizationFailed') }
            'not-found' { return (New-PostureFailReply -Phrase 'Not Found' -Code 'ResourceNotFound') }
            'server-error' { return (New-PostureFailReply -Phrase 'Internal Server Error' -Code 'InternalServerError') }
            'not-json' { return @{ ExitCode = 0; Output = @('this is not json') } }
            default { return (New-PostureRestReply -Body $script:ContainerList.$List) }
        }
    }

    # One item of a vault, as a Resource Graph row: a Recovery Services item (a VM) or an instance of a Backup vault. Source names the subscription of the
    # workload that it protects ('none': the row states no source).
    function New-TestItem {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][string]$Name, [string]$Source = 'workload')
        $workloadId = if ($Source -ceq 'none') { '' } else { New-PostureTestResourceId -Kind vm -Name $Name -Subscription $script:Sub[$Source] -ResourceGroup 'rg-source-example' }
        if ([string]::Equals([string]$Vault.type, 'Microsoft.DataProtection/backupVaults', [System.StringComparison]::Ordinal)) {
            $text = $script:InstanceRowText.Replace('{instanceId}', "$($Vault.id)/backupInstances/$Name").Replace('{instanceName}', $Name).Replace('{sourceResourceId}', $workloadId)
            $row = (ConvertFrom-Json -InputObject $text).row
            if ($Source -ceq 'none') { $row.properties.dataSourceInfo.PSObject.Properties.Remove('resourceID') }
        }
        else {
            $itemId = New-PostureTestResourceId -Kind item -Name $Name -Subscription $Vault.subscriptionId -VaultName $Vault.name
            $text = $script:ItemRowText.Replace('{itemId}', $itemId).Replace('{vmName}', $Name).Replace('{sourceResourceId}', $workloadId)
            $row = (ConvertFrom-Json -InputObject $text).row
            if ($Source -ceq 'none') { $row.properties.PSObject.Properties.Remove('sourceResourceId'); $row.properties.PSObject.Properties.Remove('virtualMachineId') }
        }
        [pscustomobject]@{ Id = [string]$row.id; Row = $row }
    }

    # Puts a vault, and the items that it holds, into the world of the test.
    function Register-TestVault {
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Vault, [object[]]$Item = @(), [switch]$Truncated, [hashtable]$GraphReply)
        $script:World.Vaults.Add($Vault)
        $rows = @($Item | ForEach-Object { $_.Row })
        $script:World.ArgReply[$Vault.id] = if ($PSBoundParameters.ContainsKey('GraphReply')) { $GraphReply } else { New-PostureGraphReply -Row $rows -Truncated:$Truncated }
    }

    function Register-Evidence {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$List, [string]$Account = $script:AccountId)
        $script:World.ContainerReply[$Account] = Get-ContainerReply -List $List
    }

    # Puts a vault, and the items that it holds, where the real Get-VaultFacts reads them too (Register-TestVault alone is for the doubles).
    function Register-RealVault {
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Vault, [object[]]$Item = @())
        Register-TestVault -Vault $Vault -Item $Item
        Add-PostureRealVault -World $script:World -Vault $Vault
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param(
            [string]$SubscriptionName = 'twin',
            [string]$CellType = 'recovery-twin-ephemeral',
            [string]$SourceGroup = 'rg-source-example',
            [object]$Manifest,
            [datetime]$Deadline = ([datetime]::UtcNow.AddMinutes(5)),
            [switch]$NoArtifacts
        )
        $subscription = $script:Sub[$SubscriptionName]
        $arguments = @{
            Stage          = 'protect'
            RunId          = 'ag-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
            SubscriptionId = $subscription
            Region         = 'westus'
            SourceCellRg   = $SourceGroup
            TwinRg         = 'rg-twin-example'
            CellType       = $CellType
            ArtifactsDir   = $(if ($NoArtifacts) { Join-Path $TestDrive 'no-such-folder' 'artifacts' } else { Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N')) })
            DeadlineUtc    = $Deadline
            Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "/subscriptions/$subscription/resourceGroups/rg-twin-example/providers/Microsoft.Network/virtualNetworks/vnet-example" } } }
        }
        if ($PSBoundParameters.ContainsKey('Manifest')) { $arguments['Manifest'] = $Manifest }
        $script:Context = New-StageContext @arguments
        $script:Context
    }

    function New-ProviderManifest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][hashtable]$Source)
        [pscustomobject]@{ spec = [pscustomobject]@{ source = [pscustomobject]$Source } }
    }

    function Invoke-Module {
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)
        if ($Preflight) { return , @(& $script:ScriptPath -Context $Context -Options $Options -Preflight) }
        $output = @(& $script:ScriptPath -Context $Context -Options $Options)
        if ($output.Count -ne 1) { throw "the module returned $($output.Count) objects, expected one" }
        $output[0]
    }

    function Get-Finding {
        [CmdletBinding()]
        param([Parameter(Mandatory)][AllowNull()]$Result, [string]$Check)
        $all = @($Result.findings)
        if ($PSBoundParameters.ContainsKey('Check')) { return @($all | Where-Object { [string]::Equals($_.id, "air-gap-pattern.$Check", [System.StringComparison]::Ordinal) }) }
        $all
    }

    function Assert-Result {
        [CmdletBinding()]
        param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][string]$State, [string]$Reason, [hashtable]$Scope)
        $check = Test-StageModuleResult -Result $Result
        $check.Valid | Should -BeTrue -Because ('the result is valid under the stage-result contract: ' + (@($check.Errors) -join '; '))
        $Result.schemaVersion | Should -BeExactly '2.0'
        $Result.stage | Should -BeExactly 'protect'
        $Result.module.id | Should -BeExactly 'air-gap-pattern'
        $Result.coverage.state | Should -BeExactly $State
        if ($PSBoundParameters.ContainsKey('Reason') -and $Reason) {
            $Result.coverage.reason | Should -BeExactly $Reason
            [void]$script:ReasonsSeen.Add($Reason)
        }
        elseif ($State -ceq 'complete') { $Result.coverage.PSObject.Properties.Name | Should -Not -Contain 'reason' }
        if ($PSBoundParameters.ContainsKey('Scope')) {
            $Result.coverage.PSObject.Properties.Name | Should -Contain 'scope'
            $Result.coverage.scope.unit | Should -BeExactly 'checks'
            foreach ($key in $Scope.Keys) { $Result.coverage.scope.$key | Should -Be $Scope[$key] -Because "coverage.scope.$key" }
        }
    }

    function Get-GraphCall { , @($script:Az.Calls | Where-Object { [string]::Equals($_.Method, 'POST', [System.StringComparison]::Ordinal) }) }
    function Get-ContainerCall { , @($script:Az.Calls | Where-Object { [string]::Equals($_.Method, 'GET', [System.StringComparison]::Ordinal) }) }
}

AfterAll {
    Uninstall-PostureFakeAz -Saved $script:AzSaved
    Uninstall-PostureStubs -State $script:Stubs
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go.
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $added = @($loaded | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loaded | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($added.Count -gt 0) { Remove-Module -Name $added -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

Describe 'air-gap-pattern' {

    BeforeEach {
        $script:World.Vaults.Clear()
        $script:World.FactsCoverage = [pscustomobject]@{ state = 'complete' }
        $script:World.ArgReply.Clear()
        $script:World.ContainerReply.Clear()
        $script:World.OnGraph = $null
        $script:Az.Calls.Clear()
        $script:Az.Violations.Clear()
        $script:Az.Unanswered.Clear()
        $world = $script:World
        Mock Get-VaultFacts -MockWith ({ [pscustomobject]@{ vaults = @($world.Vaults); coverage = $world.FactsCoverage } }.GetNewClosure())
        Mock Read-PostureBaseline -MockWith ({ $world.Baseline }.GetNewClosure())
        Mock New-PostureFinding { New-PostureFindingDouble -Check $Check -Vault $Vault -Baseline $Baseline -Preview:$Preview -Detail $Detail }
        Mock Resolve-PostureOverride { [pscustomobject]@{ findings = $Findings; applied = @(); rejected = @() } }
    }

    AfterEach {
        $script:Az.Violations.Count | Should -Be 0 -Because 'the fake az saw only arguments that the Windows shim passes safely'
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('every call that the module made had an answer; the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
        Should -Not -Invoke New-PostureFinding -ParameterFilter { ([string]$Detail).Length -gt 80 } -Because 'New-PostureFinding cuts a detail of more than 80 characters in the middle of a word'
    }

    Context 'the entrypoint and the result' {
        It 'has the stage-module entrypoint: -Context mandatory, -Options a hashtable, -Preflight a switch, nothing else mandatory' {
            $command = Get-Command -Name $script:ScriptPath
            $command.Parameters['Context'].ParameterType.FullName | Should -BeExactly 'System.Management.Automation.PSObject'
            @($command.Parameters['Context'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count | Should -Be 1
            $command.Parameters['Options'].ParameterType.FullName | Should -BeExactly 'System.Collections.Hashtable'
            $command.Parameters['Preflight'].SwitchParameter | Should -BeTrue
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)
            @($tree.ParamBlock.Parameters).Count | Should -Be 3
        }

        It 'returns one native stage-module result of the stage protect, with the descriptor id and class, in advisory mode' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different')
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'complete'
            $result.module.class | Should -BeExactly 'protection-posture'
            $result.module.maturity | Should -BeExactly 'ga'
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            @($result.measurements).Count | Should -Be 0
        }

        It 'reads the vault facts once, through Get-VaultFacts with the context and no options of its own, and the baseline once' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different')
            $null = Invoke-Module -Context (New-TestContext) -Options @{}
            Should -Invoke Get-VaultFacts -Times 1 -Exactly -ParameterFilter { $Context.Stage -ceq 'protect' -and $Options -is [hashtable] -and $Options.Count -eq 0 }
            Should -Invoke Read-PostureBaseline -Times 1 -Exactly
        }

        It 'reads the guard from the facts: no call goes to a Resource Guard proxy, whatever the guard says' {
            foreach ($name in @('rsv-guard-same', 'rsv-guard-different', 'rsv-guard-tenant', 'rsv-guard-none', 'rsv-guard-unknown')) { Register-TestVault -Vault (Get-TestVault -Name $name) }
            $null = Invoke-Module -Context (New-TestContext) -Options @{}
            @($script:Az.Calls | Where-Object { $_.Url -match '(?i)resourceguard' }).Count | Should -Be 0
            @($script:Az.Calls | Where-Object { $_.Method -cne 'POST' }).Count | Should -Be 0 -Because 'only the Resource Graph query of the items is sent'
            Should -Invoke Get-VaultFacts -Times 1 -Exactly
        }
    }

    Context 'the provider gate' {
        It 'a manifest whose backup provider is <Label> gives applies=<Applies>' -ForEach $script:ProviderCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $context = New-TestContext -Manifest (New-ProviderManifest -Source @{ backupProvider = $Provider })
            $result = Invoke-Module -Context $context -Options @{ useTwinContext = $false }
            if ($Applies) {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
                Should -Invoke Get-VaultFacts -Times 1 -Exactly
            }
            else {
                Assert-Result -Result $result -State 'not-applicable' -Reason 'provider-not-azure-backup'
                @($result.findings).Count | Should -Be 0
                Should -Invoke Get-VaultFacts -Times 0 -Exactly
                $script:Az.Calls.Count | Should -Be 0 -Because 'a module that is not applicable reads nothing'
            }
        }

        It 'the deprecated backupPartner alone names a partner provider, so the module is not applicable' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $result = Invoke-Module -Context (New-TestContext -Manifest (New-ProviderManifest -Source @{ backupPartner = 'litware-backup' })) -Options @{}
            Assert-Result -Result $result -State 'not-applicable' -Reason 'provider-not-azure-backup'
        }

        It 'a manifest with no source section, an empty manifest and no manifest at all run the module' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            foreach ($manifest in @([pscustomobject]@{ spec = [pscustomobject]@{} }, [pscustomobject]@{})) {
                $result = Invoke-Module -Context (New-TestContext -Manifest $manifest) -Options @{ useTwinContext = $false }
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            }
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
        }

        It 'a manifest that is a hashtable with the provider azure-backup runs the module' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $context = New-TestContext -Manifest ([pscustomobject]@{ spec = @{ source = @{ backupProvider = 'azure-backup' } } })
            $result = Invoke-Module -Context $context -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
        }
    }

    Context 'the options' {
        It 'refuses <Label> with unavailable(customer-config) before it reads anything' -ForEach $script:BadOptionCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $result = Invoke-Module -Context (New-TestContext) -Options $Options
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
            @($result.findings).Count | Should -Be 0
            Should -Invoke Get-VaultFacts -Times 0 -Exactly
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'accepts <Label>' -ForEach $script:GoodOptionCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $result = Invoke-Module -Context (New-TestContext) -Options $Options
            $result.coverage.state | Should -BeIn @('complete', 'partial')
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            Should -Invoke Get-VaultFacts -Times 1 -Exactly
        }

        It 'Options.intents has no effect: the same vault gives the same result with and without it' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $without = Invoke-Module -Context (New-TestContext) -Options @{}
            $with = Invoke-Module -Context (New-TestContext) -Options @{ intents = @('cross-region', 'cross-subscription', 'zonal') }
            $with.coverage.state | Should -BeExactly $without.coverage.state
            (ConvertTo-Json -InputObject $with.coverage.scope -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $without.coverage.scope -Compress)
            (@($with.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly (@($without.findings | ForEach-Object { $_.id }) -join ',')
        }
    }

    Context 'guard-isolation, from the resourceGuard facts' {
        It '<Label>' -ForEach $script:GuardCase {
            Register-TestVault -Vault (Get-TestVault -Name $Vault)
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            if ($Reason) { Assert-Result -Result $result -State $State -Reason $Reason -Scope @{ total = $Total; inspected = $Inspected; failed = $Failed } }
            else { Assert-Result -Result $result -State $State -Scope @{ total = $Total; inspected = $Inspected; failed = $Failed } }
            $found = @(Get-Finding -Result $result -Check 'guard-isolation')
            if ($Finding) {
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly $Severity
                $found[0].category | Should -BeExactly 'posture'
                $found[0].resourceRef | Should -BeExactly $script:World.Vaults[0].id
                $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'air-gap-pattern.guard-isolation' -Detail $Detail)
            }
            else { $found.Count | Should -Be 0 }
            @(Get-Finding -Result $result).Count | Should -Be $found.Count -Because 'no other check has an intent here'
        }

        It 'a vault that has a read error is Unknown whatever its facts say: failed(rbac) for a denied read, failed(engine-error) for another' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different' -ReadError @('rbac'))
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'rbac' -Scope @{ total = 1; inspected = 0; failed = 1 }
            $script:World.Vaults.Clear()
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none' -ReadError @('something-else'))
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
        }

        It 'a read error written <ReadErrorWord> is not a token of the facts (rbac or timeout): failed(engine-error), never rbac and never timeout' -ForEach @(@{ ReadErrorWord = 'RBAC' }, @{ ReadErrorWord = 'Rbac' }, @{ ReadErrorWord = 'TIMEOUT' }, @{ ReadErrorWord = 'Timeout' }) {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different' -ReadError @($ReadErrorWord))
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; timedOut = 0; failed = 1 }
            @($result.findings).Count | Should -Be 0
        }

        It 'a vault whose facts timed out (a read error timeout) is Unknown: unavailable(timeout), the guard unit timed out and did not fail' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different' -ReadError @('timeout'))
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'timeout' -Scope @{ total = 1; inspected = 0; timedOut = 1; failed = 0 }
            @($result.findings).Count | Should -Be 0
        }

        It 'a vault whose read errors are <Label> has the reason <Reason>: timeout, then rbac, then engine-error, whatever the order of the entries' -ForEach $script:ReadErrorOrderCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different' -ReadError $ReadErrors)
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            if ($Reason -ceq 'timeout') { Assert-Result -Result $result -State 'unavailable' -Reason $Reason -Scope @{ total = 1; inspected = 0; timedOut = 1; failed = 0 } }
            else { Assert-Result -Result $result -State 'unavailable' -Reason $Reason -Scope @{ total = 1; inspected = 0; timedOut = 0; failed = 1 } }
            @($result.findings).Count | Should -Be 0
        }

        It 'two vaults, one denied and one that timed out, are partial(timeout), not partial(rbac), and keep the finding of the readable vault' {
            $readable = Get-TestVault -Name 'rsv-guard-same'
            Register-TestVault -Vault $readable
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none-2' -ReadError @('rbac'))
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different' -ReadError @('timeout'))
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'partial' -Reason 'timeout' -Scope @{ total = 3; inspected = 1; timedOut = 1; failed = 1 }
            $found = @(Get-Finding -Result $result -Check 'guard-isolation')
            $found.Count | Should -Be 1
            $found[0].resourceRef | Should -BeExactly $readable.id
        }

        It 'a vault that has a read error still has its other checks: the item and drill checks do not need its facts' {
            $vault = Get-TestVault -Name 'rsv-guard-different' -ReadError @('rbac')
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault')
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{}
            Assert-Result -Result $result -State 'partial' -Reason 'rbac' -Scope @{ total = 3; inspected = 2; failed = 1 }
            (@(Get-Finding -Result $result | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'air-gap-pattern.vault-isolation,air-gap-pattern.drill-isolation'
        }
    }

    Context 'the guard words are compared case-sensitively: another spelling is an Unknown guard, a failed unit' {
        It '<Label>' -ForEach $script:GuardWordCase {
            $testVault = Get-TestVault -Name 'rsv-guard-none'
            $testVault.facts.resourceGuard = [pscustomobject]@{ state = $StateWord; isolation = $IsolationWord }
            Register-TestVault -Vault $testVault
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            $found = @(Get-Finding -Result $result -Check 'guard-isolation')
            if ($Expect -ceq 'Unknown') {
                Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
                @($result.findings).Count | Should -Be 0 -Because 'a word in another spelling is not a guard word: no guard, no verdict, a failed unit'
            }
            elseif ($Expect -ceq 'NoUnit') {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0; failed = 0 }
                @($result.findings).Count | Should -Be 0
            }
            elseif ($Expect -ceq 'Ready') {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                @($result.findings).Count | Should -Be 0
            }
            else {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                $found.Count | Should -Be 1
                @($result.findings).Count | Should -Be 1
                if ($Expect -ceq 'Same') {
                    $found[0].severity | Should -BeExactly 'medium'
                    $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'air-gap-pattern.guard-isolation' -Detail '')
                }
                else {
                    $found[0].severity | Should -BeExactly 'info'
                    $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'air-gap-pattern.guard-isolation' -Detail 'inferred in another tenant (a subscription that the caller cannot see)')
                }
            }
        }
    }

    Context 'drill-isolation: the twin subscription against the subscription of the vault' {
        It '<Label>' -ForEach $script:DrillCase {
            Register-TestVault -Vault (Get-TestVault -Name $Vault)
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName $Twin) -Options @{ useTwinContext = $UseTwin }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = $Total; inspected = $Inspected; failed = 0 }
            $found = @(Get-Finding -Result $result -Check 'drill-isolation')
            if ($Finding) {
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly 'low'
                $found[0].resourceRef | Should -BeExactly $script:World.Vaults[0].id
                $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'air-gap-pattern.drill-isolation' -Detail '')
            }
            else { $found.Count | Should -Be 0 }
            @(Get-Finding -Result $result).Count | Should -Be $found.Count
        }

        It 'the subscriptions are compared without letter case' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            $context = New-TestContext -SubscriptionName 'twin'
            $context.Twin.SubscriptionId = $script:Sub['vault'].ToUpperInvariant()
            $result = Invoke-Module -Context $context -Options @{}
            @(Get-Finding -Result $result -Check 'drill-isolation').Count | Should -Be 1
        }

        It 'a twin subscription that is not a subscription id, or is missing, gives no intent: no unit, no finding' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            $context = New-TestContext -SubscriptionName 'vault'
            $context.Twin.SubscriptionId = 'not-a-subscription'
            $result = Invoke-Module -Context $context -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
            @($result.findings).Count | Should -Be 0
            $context = New-TestContext -SubscriptionName 'vault'
            $context.Twin.PSObject.Properties.Remove('SubscriptionId')
            $result = Invoke-Module -Context $context -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
        }

        It 'a vault that states no subscription cannot be compared: failed, never a pass' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            $vault.subscriptionId = ''
            Register-TestVault -Vault $vault -GraphReply (New-PostureGraphReply)
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{}
            $result.coverage.state | Should -Not -BeExactly 'complete'
            @(Get-Finding -Result $result -Check 'drill-isolation').Count | Should -Be 0
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        }

        It 'with useTwinContext false and a twin in the subscription of the vault, no Azure call is made for the drill and no finding is made' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different')
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{ useTwinContext = $false }
            @(Get-Finding -Result $result -Check 'drill-isolation').Count | Should -Be 0
            $withTwin = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{ useTwinContext = $true }
            @(Get-Finding -Result $withTwin -Check 'drill-isolation').Count | Should -Be 1 -Because 'the same vault gives the finding with useTwinContext true'
        }
    }

    Context 'vault-isolation: the protected items that lie in the subscription of the vault' {
        It '<Label>' -ForEach $script:ItemCase {
            $testVault = Get-TestVault -Name $Vault
            $itemList = @(for ($index = 0; $index -lt @($Items).Count; $index++) { New-TestItem -Vault $testVault -Name "vm-example-$($index + 1)" -Source $Items[$index] })
            Register-TestVault -Vault $testVault -Item $itemList
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            if ($Reason) { Assert-Result -Result $result -State $State -Reason $Reason -Scope @{ total = $Total; inspected = $Inspected; failed = $Failed } }
            else { Assert-Result -Result $result -State $State -Scope @{ total = $Total; inspected = $Inspected; failed = $Failed } }
            $found = @(Get-Finding -Result $result -Check 'vault-isolation')
            if ($Finding) {
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly 'medium'
                $found[0].resourceRef | Should -BeExactly $testVault.id
                $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'air-gap-pattern.vault-isolation' -Detail $Detail)
            }
            else { $found.Count | Should -Be 0 }
        }

        It 'compares the subscriptions without letter case: an item whose source id is in capital letters is in the subscription of the vault' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            $item = New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault'
            $item.Row.properties.sourceResourceId = $item.Row.properties.sourceResourceId.ToUpperInvariant()
            $item.Row.properties.virtualMachineId = $item.Row.properties.virtualMachineId.ToUpperInvariant()
            Register-TestVault -Vault $vault -Item @($item)
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            @(Get-Finding -Result $result -Check 'vault-isolation').Count | Should -Be 1
        }

        It 'reads the source of an item from virtualMachineId when sourceResourceId is absent, and of an instance from dataSourceInfo.resourceID' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            $item = New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault'
            $item.Row.properties.PSObject.Properties.Remove('sourceResourceId')
            Register-TestVault -Vault $vault -Item @($item)
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            @(Get-Finding -Result $result -Check 'vault-isolation').Count | Should -Be 1
            $script:World.Vaults.Clear()
            $backup = Get-TestVault -Name 'bvault-guard-none'
            Register-TestVault -Vault $backup -Item @(New-TestItem -Vault $backup -Name 'disk-example-1' -Source 'vault')
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            @(Get-Finding -Result $result -Check 'vault-isolation').Count | Should -Be 1
        }

        It 'a row that belongs to another vault is not an item of this one' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            $other = Get-TestVault -Name 'rsv-guard-none-2'
            $foreign = New-TestItem -Vault $other -Name 'vm-example-1' -Source 'vault'
            Register-TestVault -Vault $vault -GraphReply (New-PostureGraphReply -Row @($foreign.Row))
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
            @($result.findings).Count | Should -Be 0
        }

        It 'a Resource Graph query that fails is a failed unit: unavailable(rbac) for a denied read, unavailable(engine-error) for the rest' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            Register-TestVault -Vault $vault -GraphReply (New-PostureFailReply)
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'rbac' -Scope @{ total = 1; inspected = 0; failed = 1 }
            $script:World.Vaults.Clear()
            Register-TestVault -Vault $vault -GraphReply (New-PostureFailReply -Phrase 'Internal Server Error' -Code 'InternalServerError')
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
        }

        It 'a Resource Graph answer that is cut gives partial(timeout) when no item shows the finding, and keeps the finding when one does' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload') -Truncated
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'timeout' -Scope @{ total = 1; inspected = 0; timedOut = 1 }
            $script:World.Vaults.Clear()
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault') -Truncated
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'partial' -Reason 'timeout' -Scope @{ total = 1; inspected = 1 }
            @(Get-Finding -Result $result -Check 'vault-isolation').Count | Should -Be 1
            (@(Get-Finding -Result $result -Check 'vault-isolation')[0]).title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'air-gap-pattern.vault-isolation' -Detail 'at least 1 of 1 item(s) examined are in the subscription of the vault')
        }

        It 'reads the flag of the answer when it is <Case> as an answer that is <Kind>' -ForEach $script:TruncatedFlagCase {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            $item = New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload'
            Register-TestVault -Vault $vault -Item @($item)
            $answer = [ordered]@{ Rows = @($item.Row) }
            if ($Has) { $answer['Truncated'] = $Flag }
            $planted = [pscustomobject]$answer
            Mock Invoke-ScanAzGraph -MockWith ({ $planted }.GetNewClosure())
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            switch -CaseSensitive ($Kind) {
                'cut' { Assert-Result -Result $result -State 'unavailable' -Reason 'timeout' -Scope @{ total = 1; inspected = 0; timedOut = 1 } }
                'whole' { Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 } }
                default {
                    Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
                    @($result.findings).Count | Should -Be 0 -Because 'a list of items that cannot be trusted is not judged'
                }
            }
        }

        It 'a Resource Graph answer that is cut and holds no row is a timed out unit (nobody knows whether the vault holds an item)' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            Register-TestVault -Vault $vault -Truncated
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'timeout' -Scope @{ total = 1; inspected = 0; timedOut = 1 }
        }
    }

    Context 'the cap of Options.maxItems' {
        It 'judges at most maxItems items: a vault whose items are cut and show no item in its own subscription is skipped, never a pass' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            Register-TestVault -Vault $vault -Item @(1..5 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' })
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; maxItems = 2 }
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config' -Scope @{ total = 1; inspected = 0; skipped = 1; failed = 0; timedOut = 0 }
        }

        It 'a finding among the judged items is conclusive and says that there may be more' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            $items = @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault') + @(2..5 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' })
            Register-TestVault -Vault $vault -Item $items
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; maxItems = 2 }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0 }
            (@(Get-Finding -Result $result -Check 'vault-isolation')[0]).title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'air-gap-pattern.vault-isolation' -Detail 'at least 1 of 2 item(s) examined are in the subscription of the vault')
        }

        It 'a cap equal to the number of items is complete (the bound is inclusive)' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            Register-TestVault -Vault $vault -Item @(1..3 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' })
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; maxItems = 3 }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0 }
        }

        It 'the items are taken in the ordinal order of their ids, on every machine: with a cap of 1 the item vmb-1 is judged before vm_a-1' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            Register-TestVault -Vault $vault -Item @((New-TestItem -Vault $vault -Name 'vm_a-1' -Source 'vault'), (New-TestItem -Vault $vault -Name 'vmb-1' -Source 'workload'))
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; maxItems = 1 }
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config' -Scope @{ total = 1; inspected = 0; skipped = 1 }
            @($result.findings).Count | Should -Be 0 -Because 'the item in the subscription of the vault comes second and is not judged'
        }

        It 'the default cap is 50: 51 items in another subscription are skipped, 50 are complete' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            Register-TestVault -Vault $vault -Item @(1..51 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' })
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config' -Scope @{ total = 1; inspected = 0; skipped = 1 }
            $script:World.Vaults.Clear()
            Register-TestVault -Vault $vault -Item @(1..50 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' })
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0 }
        }

        It 'the cap counts the items of all vaults together, in the order of the vault ids: the second vault is cut' {
            $first = Get-TestVault -Name 'rsv-guard-none'
            $second = Get-TestVault -Name 'rsv-guard-none-2'
            Register-TestVault -Vault $second -Item @(1..3 | ForEach-Object { New-TestItem -Vault $second -Name "vm-second-$_" -Source 'workload' })
            Register-TestVault -Vault $first -Item @(1..3 | ForEach-Object { New-TestItem -Vault $first -Name "vm-first-$_" -Source 'workload' })
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; maxItems = 4 }
            Assert-Result -Result $result -State 'partial' -Reason 'customer-config' -Scope @{ total = 2; inspected = 1; skipped = 1 }
        }
    }

    Context 'an inferred separate-tenant guard makes the isolation checks info' {
        It 'caps the vault-isolation and the drill-isolation findings of that vault at info, and reports the guard as info' {
            $vault = Get-TestVault -Name 'rsv-guard-tenant'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault')
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 3; inspected = 3 }
            (@(Get-Finding -Result $result | ForEach-Object { '{0}={1}' -f $_.id, $_.severity }) -join ',') | Should -BeExactly 'air-gap-pattern.vault-isolation=info,air-gap-pattern.guard-isolation=info,air-gap-pattern.drill-isolation=info'
        }

        It 'does not cap the findings of a vault whose guard is in the subscription of the vault, or in another one' {
            foreach ($name in @('rsv-guard-same', 'rsv-guard-different')) {
                $script:World.Vaults.Clear()
                $vault = Get-TestVault -Name $name
                Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault')
                $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{}
                $severity = @(Get-Finding -Result $result -Check 'vault-isolation')[0].severity
                $severity | Should -BeExactly 'medium' -Because $name
                @(Get-Finding -Result $result -Check 'drill-isolation')[0].severity | Should -BeExactly 'low' -Because $name
            }
        }

        It 'caps by copy: the finding that New-PostureFinding returned is not changed, and the copy keeps every other member' {
            $vault = Get-TestVault -Name 'rsv-guard-tenant'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault')
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            $finding = @(Get-Finding -Result $result -Check 'vault-isolation')[0]
            $finding.severity | Should -BeExactly 'info'
            $finding.remediation | Should -BeExactly $script:Baseline.checks['air-gap-pattern.vault-isolation'].remediation
            $finding.resourceRef | Should -BeExactly $vault.id
            $finding.category | Should -BeExactly 'posture'
            Should -Invoke New-PostureFinding -Times 2 -Exactly -ParameterFilter { $Check -ceq 'air-gap-pattern.vault-isolation' -or $Check -ceq 'air-gap-pattern.guard-isolation' }
        }
    }

    Context 'evidence-immutability: the container list of the evidence account' {
        It 'without Options.evidenceStorageAccountId the check is not applicable: no call, no unit, no finding' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
            (Get-ContainerCall).Count | Should -Be 0
            @(Get-Finding -Result $result -Check 'evidence-immutability').Count | Should -Be 0
        }

        It '<Label>' -ForEach $script:EvidenceCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            Register-Evidence -List $List
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
            $found = @(Get-Finding -Result $result -Check 'evidence-immutability')
            if ($Finding) {
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly 'medium'
                $found[0].resourceRef | Should -BeExactly $script:AccountId
                $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'air-gap-pattern.evidence-immutability' -Detail $Detail)
            }
            else { $found.Count | Should -Be 0 }
        }

        It 'an answer that cannot be judged is a failed unit, never a pass: <Label>' -ForEach $script:EvidenceFailureCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            Register-Evidence -List $List
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            Assert-Result -Result $result -State 'unavailable' -Reason $Reason -Scope @{ total = 1; inspected = 0; failed = 1 }
            @($result.findings).Count | Should -Be 0
        }

        It 'reads a recorded container list: two containers (one with a policy and version-level immutability, one with neither) are ready' {
            $recorded = Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'api' 'blobImmutability' 'containers.json'
            if (-not (Test-Path -LiteralPath $recorded -PathType Leaf)) {
                Set-ItResult -Skipped -Because 'the recorded container list of a live read is published with the live validation, not before'
                return
            }
            $live = Get-Content -LiteralPath $recorded -Raw | ConvertFrom-Json
            @($live.value).Count | Should -Be 2
            @($live.value | Where-Object { $_.properties.hasImmutabilityPolicy -eq $true -and $_.properties.immutableStorageWithVersioning.enabled -eq $true }).Count | Should -Be 1
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $script:World.ContainerReply[$script:AccountId] = New-PostureRestReply -Body $live
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            @($result.findings).Count | Should -Be 0
            $live.value[0].properties.hasImmutabilityPolicy = $false
            $live.value[0].properties.immutableStorageWithVersioning.enabled = $false
            $script:World.ContainerReply[$script:AccountId] = New-PostureRestReply -Body $live
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            @(Get-Finding -Result $result -Check 'evidence-immutability').Count | Should -Be 1 -Because 'with the protected container made unprotected, none is left'
        }

        It 'sends one GET to the container list of the account on the pinned api-version, and nothing else' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            Register-Evidence -List 'policy-only'
            $null = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            (Get-ContainerCall).Count | Should -Be 1
            (Get-ContainerCall)[0].Url | Should -BeExactly ('https://management.azure.com' + $script:AccountId + '/blobServices/default/containers?api-version=2025-01-01')
            (Get-ContainerCall)[0].Body | Should -BeNullOrEmpty
            (Get-GraphCall).Count | Should -Be 1 -Because 'the one Resource Graph query of the one vault'
        }

        It 'the finding carries the account id as resourceRef and never a name of a container' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            Register-Evidence -List 'none-protected'
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            $text = ConvertTo-Json -InputObject $result -Depth 20 -Compress
            $text.IndexOf('evidence-a', [System.StringComparison]::OrdinalIgnoreCase) | Should -BeLessThan 0
            $text.IndexOf('evidence-b', [System.StringComparison]::OrdinalIgnoreCase) | Should -BeLessThan 0
            @(Get-Finding -Result $result -Check 'evidence-immutability')[0].resourceRef | Should -BeExactly $script:AccountId
        }

        It 'the account of the evidence is read once for all vaults, however many there are' {
            foreach ($name in @('rsv-guard-none', 'rsv-guard-none-2', 'bvault-guard-none')) { Register-TestVault -Vault (Get-TestVault -Name $name) }
            Register-Evidence -List 'none-protected'
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            (Get-ContainerCall).Count | Should -Be 1
            @(Get-Finding -Result $result -Check 'evidence-immutability').Count | Should -Be 1
        }

        It 'an evidence read that is the only failure keeps the findings of the vaults: partial' {
            $vault = Get-TestVault -Name 'rsv-guard-same'
            Register-TestVault -Vault $vault
            Register-Evidence -List 'forbidden'
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            Assert-Result -Result $result -State 'partial' -Reason 'rbac' -Scope @{ total = 2; inspected = 1; failed = 1 }
            @(Get-Finding -Result $result -Check 'guard-isolation').Count | Should -Be 1
        }
    }

    Context 'an intent with no readable vault is unavailable, never a pass' {
        It 'no vault at all is unavailable(no-vaults-found) whatever the options are' {
            $script:World.FactsCoverage = [pscustomobject]@{ state = 'unavailable'; reason = 'no-vaults-found' }
            $result = Invoke-Module -Context (New-TestContext) -Options @{ evidenceStorageAccountId = $script:AccountId }
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-vaults-found'
            @($result.findings).Count | Should -Be 0
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'a facts list with no vault is unavailable(no-vaults-found) even when its coverage says complete' {
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-vaults-found'
        }

        It 'a facts coverage that is unavailable for another reason keeps that reason' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $script:World.FactsCoverage = [pscustomobject]@{ state = 'unavailable'; reason = 'rbac' }
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'rbac'
        }

        It 'a vault limit of Get-VaultFacts (partial, vault-limit) is partial(vault-limit) even when every vault read fine' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different')
            $script:World.FactsCoverage = [pscustomobject]@{ state = 'partial'; reason = 'vault-limit' }
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'partial' -Reason 'vault-limit' -Scope @{ total = 1; inspected = 1 }
        }

        It '<Label>' -ForEach $script:FactsReasonCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different')
            $script:World.FactsCoverage = [pscustomobject]@{ state = $CoverageState; reason = $ReasonWord }
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            if ($CoverageState -ceq 'partial') { Assert-Result -Result $result -State 'partial' -Reason $Expect -Scope @{ total = 1; inspected = 1 } }
            else { Assert-Result -Result $result -State 'unavailable' -Reason $Expect }
            @($result.findings).Count | Should -Be 0
        }

        It '<Label>, and the artifact holds the vault only when its type is documented' -ForEach $script:VaultTypeCase {
            $vault = Get-TestVault -Name $VaultName
            if ($TypeWord -ceq '<missing>') { $vault.PSObject.Properties.Remove('type') } else { $vault.type = $TypeWord }
            Register-TestVault -Vault $vault
            $context = New-TestContext
            $result = Invoke-Module -Context $context -Options @{ useTwinContext = $false }
            if ($Judged) { Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 } }
            else { Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 2; inspected = 0; failed = 2 } }
            @($result.findings).Count | Should -Be $(if ($Judged) { 1 } else { 0 }) -Because 'the guard of a judged vault is in its subscription; a vault of an unknown type is judged by nothing'
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'air-gap-pattern.json') -Raw
            @((ConvertFrom-Json -InputObject $artifactText).vaults).Count | Should -Be $(if ($Judged) { 1 } else { 0 })
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
        }

        It 'a facts coverage that is missing or has a state that the module does not know is never complete' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different')
            foreach ($coverage in @([pscustomobject]@{}, [pscustomobject]@{ state = 'bogus' }, [pscustomobject]@{ state = 'COMPLETE' })) {
                $script:World.FactsCoverage = $coverage
                $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
                $result.coverage.state | Should -Not -BeExactly 'complete'
                (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            }
        }

        It 'a facts coverage with <Label> ends the module unavailable(engine-error) with no read after the facts: the group rule, the same word as the vault modules and the inventory give' -ForEach $script:UnknownStateCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different')
            Register-Evidence -List 'forbidden'
            $script:World.FactsCoverage = $Coverage
            $context = New-TestContext
            $result = Invoke-Module -Context $context -Options @{ evidenceStorageAccountId = $script:AccountId }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
            @($result.findings).Count | Should -Be 0 -Because 'a vault list that came with a coverage that nobody understands is not judged'
            $script:Az.Calls.Count | Should -Be 0 -Because 'an unknown state of the facts is not read any further: no query of the protected items and no read of the evidence account follow the facts'
            Should -Invoke Get-VaultFacts -Times 1 -Exactly
            Should -Not -Invoke New-PostureFinding
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'air-gap-pattern.json') -Raw
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
        }

        It 'a facts coverage that is null, and a state that is null, end the module unavailable(engine-error) with no read after the facts' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different')
            Register-Evidence -List 'forbidden'
            foreach ($coverage in @($null, [pscustomobject]@{ state = $null })) {
                $script:Az.Calls.Clear()
                $script:World.FactsCoverage = $coverage
                $result = Invoke-Module -Context (New-TestContext) -Options @{ evidenceStorageAccountId = $script:AccountId }
                Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
                @($result.findings).Count | Should -Be 0
                $script:Az.Calls.Count | Should -Be 0
            }
        }

        It 'the known states are not the unknown one: complete reads on (the control of the rows above)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-different')
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            @($script:Az.Calls).Count | Should -BeGreaterThan 0 -Because 'a state that the module knows is read on: this is what the unknown state must not do'
        }

        It 'two vaults, one readable and one denied, are partial(rbac) and keep the finding of the readable one' {
            $readable = Get-TestVault -Name 'rsv-guard-same'
            $denied = Get-TestVault -Name 'rsv-guard-none-2' -ReadError @('rbac')
            Register-TestVault -Vault $readable
            Register-TestVault -Vault $denied
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'partial' -Reason 'rbac' -Scope @{ total = 2; inspected = 1; failed = 1 }
            $found = @(Get-Finding -Result $result -Check 'guard-isolation')
            $found.Count | Should -Be 1
            $found[0].resourceRef | Should -BeExactly $readable.id
        }

        It 'a throw of Get-VaultFacts is unavailable(engine-error), never a throw and never a pass' {
            Mock Get-VaultFacts { throw 'the vault read failed' }
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }

        It 'a ScanDeadlineExceeded from Get-VaultFacts is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Mock Get-VaultFacts { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext) -Options @{} } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }

        It 'a baseline that cannot be read is unavailable(baseline-invalid), and any other failure of the baseline read is engine-error' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            Mock Read-PostureBaseline { throw ([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('the baseline is invalid'), 'BaselineInvalid', [System.Management.Automation.ErrorCategory]::InvalidData, $null)) }
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'baseline-invalid'
            Mock Read-PostureBaseline { throw 'something else' }
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }

        It 'a baseline error id written <ErrorId> is not BaselineInvalid: unavailable(engine-error), never baseline-invalid' -ForEach @(@{ ErrorId = 'baselineinvalid' }, @{ ErrorId = 'BASELINEINVALID' }) {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            Mock Read-PostureBaseline -MockWith ({ throw ([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('the baseline is invalid'), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $null)) }.GetNewClosure())
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }

        It 'a New-PostureFinding that throws is unavailable(engine-error)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            Mock New-PostureFinding { throw 'no such check' }
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }
    }

    Context 'the deadline' {
        It 'with a deadline that has passed it returns a valid result, raises nothing and calls no az' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload')
            Register-Evidence -List 'policy-only'
            $result = Invoke-Module -Context (New-TestContext -Deadline ([datetime]::UtcNow.AddSeconds(-1))) -Options @{ evidenceStorageAccountId = $script:AccountId }
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -Not -BeExactly 'complete'
            $script:Az.Calls.Count | Should -Be 0 -Because 'the wrapper refuses a call after the deadline before az starts'
        }

        It 'a deadline that passes after the items were read leaves the evidence read timed out: unavailable(timeout)' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            Register-TestVault -Vault $vault
            Register-Evidence -List 'policy-only'
            $context = New-TestContext
            $script:World.OnGraph = ({ $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }.GetNewClosure())
            $result = Invoke-Module -Context $context -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            Assert-Result -Result $result -State 'unavailable' -Reason 'timeout' -Scope @{ total = 1; inspected = 0; timedOut = 1; failed = 0 }
            (Get-ContainerCall).Count | Should -Be 0
        }

        It 'a ScanDeadlineExceeded from the baseline read is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            Mock Read-PostureBaseline { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext) -Options @{} } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }

        It 'a ScanDeadlineExceeded from the Resource Graph query of the items is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            Mock Invoke-ScanAzGraph { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext) -Options @{} } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }

        It 'a ScanDeadlineExceeded from New-PostureFinding is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            Mock New-PostureFinding { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext) -Options @{} } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }

        It 'a ScanDeadlineExceeded from Resolve-PostureOverride is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            Mock Resolve-PostureOverride { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext) -Options @{ overrides = @(@{ checkId = 'air-gap-pattern.guard-isolation' }) } } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }
    }

    Context 'the module only reads' {
        It 'every call that the fake az recorded is a GET of the container list or a POST of a Resource Graph query, on management.azure.com, at the pinned api-versions' {
            $first = Get-TestVault -Name 'rsv-guard-none'
            $second = Get-TestVault -Name 'bvault-guard-none'
            Register-TestVault -Vault $first -Item @(New-TestItem -Vault $first -Name 'vm-example-1' -Source 'workload')
            Register-TestVault -Vault $second -Item @(New-TestItem -Vault $second -Name 'disk-example-1' -Source 'workload')
            Register-Evidence -List 'policy-only'
            $result = Invoke-Module -Context (New-TestContext) -Options @{ evidenceStorageAccountId = $script:AccountId }
            $script:Az.Calls.Count | Should -Be 3
            foreach ($call in $script:Az.Calls) {
                $call.Method | Should -BeIn @('GET', 'POST')
                $call.Url | Should -Match '\Ahttps://management\.azure\.com/'
                if ($call.Method -ceq 'GET') {
                    $call.Url | Should -Match '/blobServices/default/containers\?api-version=2025-01-01\z'
                    $call.Body | Should -BeNullOrEmpty
                }
                else {
                    $call.Url | Should -BeExactly 'https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01'
                    $query = [string](ConvertFrom-Json -InputObject $call.Body).query
                    $query | Should -Match '\Arecoveryservicesresources\r?\n\| where '
                    $query | Should -Not -Match '(?i)\.(set|append|ingest|drop|alter|create|delete)\b'
                    $query | Should -Not -Match ';'
                }
            }
            (Get-GraphCall).Count | Should -Be 2 -Because 'one query for each vault, not one for each item'
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 5; inspected = 5 }
        }

        It 'the Resource Graph query of a Recovery Services vault asks for the items of that vault whose workload lies in Azure, and the query of a Backup vault for its instances' {
            $rsv = Get-TestVault -Name 'rsv-guard-none'
            $backup = Get-TestVault -Name 'bvault-guard-none'
            Register-TestVault -Vault $rsv
            Register-TestVault -Vault $backup
            $null = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            $queries = @((Get-GraphCall) | ForEach-Object { [string](ConvertFrom-Json -InputObject $_.Body).query })
            $queries.Count | Should -Be 2
            $rsvQuery = @($queries | Where-Object { $_ -like "*protecteditems*" })[0]
            $rsvQuery | Should -BeLike "*| where id startswith '$($rsv.id)/'*"
            $rsvQuery | Should -BeLike "*in~ ('AzureIaasVM', 'AzureStorage', 'AzureWorkload', 'AzureSql')*"
            $backupQuery = @($queries | Where-Object { $_ -like "*backupinstances*" })[0]
            $backupQuery | Should -BeLike "*microsoft.dataprotection/backupvaults/backupinstances*"
            $backupQuery | Should -BeLike "*| where id startswith '$($backup.id)/'*"
            $backupQuery | Should -Not -BeLike '*backupManagementType*'
        }

        It 'the Resource Graph query is scoped to one subscription: the one of the vault' {
            $vault = Get-TestVault -Name 'rsv-guard-none' -SubscriptionName 'other'
            Register-TestVault -Vault $vault
            $null = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            $body = ConvertFrom-Json -InputObject (Get-GraphCall)[0].Body
            @($body.subscriptions).Count | Should -Be 1
            $body.subscriptions[0] | Should -BeExactly $script:Sub['other']
        }

        It 'a vault id that is not a vault of the type is refused before a query is sent: a failed unit, never a pass' {
            $vault = Get-TestVault -Name 'rsv-guard-none'
            $vault.id = "$($vault.id)' | project x //"
            Register-TestVault -Vault $vault -GraphReply (New-PostureGraphReply)
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
            (Get-GraphCall).Count | Should -Be 0
        }

        It 'the fake az records a write when one is made (so that the assertions above can fail): a PUT through the wrapper is a PUT in the call list' {
            $script:Az.Handler = { @{ ExitCode = 0; Output = @('{}') } }
            try {
                $null = Invoke-ScanAzRest -Context (New-TestContext) -Method PUT -Uri 'https://management.azure.com/subscriptions/x/resourceGroups/y?api-version=2021-04-01' -Body @{ a = 1 }
            }
            finally { $script:Az.Handler = $script:HandlerMain }
            @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' }).Count | Should -Be 1
        }

        It 'the script text sends no verb but the default one: no -Method argument, no az, no Invoke-RestMethod, no Start-Process' {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)
            $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
            $names = @($commands | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
            $names | Should -Not -Contain 'az'
            foreach ($forbidden in @('Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Invoke-Expression', 'Invoke-Command', 'Set-AzContext', 'Connect-AzAccount')) { $names | Should -Not -Contain $forbidden }
            $rest = @($commands | Where-Object { $_.GetCommandName() -ceq 'Invoke-ScanAzRest' })
            $rest.Count | Should -BeGreaterThan 0
            foreach ($command in $rest) {
                @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ieq 'Method' }).Count | Should -Be 0
            }
        }

        It 'the script holds no subscription id, tenant id or other GUID literal' {
            $text = Get-Content -LiteralPath $script:ScriptPath -Raw
            [regex]::Matches($text, '\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b').Count | Should -Be 0
        }
    }

    Context 'the findings' {
        It 'carry the id of the check, a vault id as resourceRef, and never a name, an id or a key of an item or of the workload that it protects' {
            $vault = Get-TestVault -Name 'rsv-guard-same'
            $items = @((New-TestItem -Vault $vault -Name 'vm-secret-name-1' -Source 'vault'), (New-TestItem -Vault $vault -Name 'vm-secret-name-2' -Source 'vault'))
            Register-TestVault -Vault $vault -Item $items
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{}
            @($result.findings).Count | Should -Be 3
            $text = ConvertTo-Json -InputObject $result -Depth 20 -Compress
            foreach ($forbidden in @('vm-secret-name', 'iaasvmcontainerv2', 'protectedItems', 'rg-source-example', $script:Sub['workload'])) {
                $text.IndexOf($forbidden, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeLessThan 0 -Because "the result must not hold '$forbidden'"
            }
            foreach ($finding in @($result.findings)) {
                $finding.id | Should -BeLike 'air-gap-pattern.*'
                $finding.resourceRef | Should -BeExactly $vault.id
            }
        }

        It 'carry the severity that the baseline gives and the remediation that the baseline holds, for each of the four checks' {
            $vault = Get-TestVault -Name 'rsv-guard-same'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault')
            Register-Evidence -List 'none-protected'
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{ evidenceStorageAccountId = $script:AccountId }
            $expected = @{ 'vault-isolation' = 'medium'; 'guard-isolation' = 'medium'; 'drill-isolation' = 'low'; 'evidence-immutability' = 'medium' }
            foreach ($check in $expected.Keys) {
                $found = @(Get-Finding -Result $result -Check $check)
                $found.Count | Should -Be 1 -Because $check
                $found[0].severity | Should -BeExactly $expected[$check] -Because $check
                $found[0].severity | Should -BeExactly $script:Baseline.checks["air-gap-pattern.$check"].severity -Because $check
                $found[0].remediation | Should -BeExactly $script:Baseline.checks["air-gap-pattern.$check"].remediation -Because $check
            }
            Should -Invoke New-PostureFinding -Times 4 -Exactly
            Should -Invoke New-PostureFinding -Times 1 -Exactly -ParameterFilter { $Check -ceq 'air-gap-pattern.evidence-immutability' -and $Vault.id -ceq $script:AccountId -and $Baseline.id -ceq 'forge-protection-baseline' }
        }

        It 'are ordered by vault id and then vault-isolation, guard-isolation, drill-isolation, with the evidence finding last' {
            $zulu = Get-TestVault -Name 'rsv-guard-same'
            $alpha = Get-TestVault -Name 'rsv-guard-none-2'
            Register-TestVault -Vault $zulu -Item @(New-TestItem -Vault $zulu -Name 'vm-example-1' -Source 'vault')
            Register-TestVault -Vault $alpha -Item @(New-TestItem -Vault $alpha -Name 'vm-example-2' -Source 'vault')
            Register-Evidence -List 'none-protected'
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{ evidenceStorageAccountId = $script:AccountId }
            $order = @($result.findings | ForEach-Object { '{0}|{1}' -f (Split-Path -Leaf $_.resourceRef), $_.id.Substring('air-gap-pattern.'.Length) })
            $order -join ' ' | Should -BeExactly 'rsv-guard-none-2|vault-isolation rsv-guard-none-2|drill-isolation rsv-guard-same|vault-isolation rsv-guard-same|guard-isolation rsv-guard-same|drill-isolation stevidence001|evidence-immutability'
        }
    }

    Context 'the overrides (Resolve-PostureOverride is in ProtectionPosture.psm1; the module calls it)' {
        It 'with Options.overrides it passes the findings and the overrides to Resolve-PostureOverride and keeps what it returns' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $override = @{ checkId = 'air-gap-pattern.guard-isolation'; vaultId = '*'; reason = 'accepted for the test'; approvedBy = 'a person'; approvedAtUtc = '2026-11-09T00:00:00Z'; expiresUtc = '2026-12-01T00:00:00Z' }
            Mock Resolve-PostureOverride {
                $lowered = @($Findings | ForEach-Object { $copy = [pscustomobject]@{}; foreach ($p in $_.PSObject.Properties) { Add-Member -InputObject $copy -NotePropertyName $p.Name -NotePropertyValue $p.Value }; $copy.severity = 'info'; $copy })
                [pscustomobject]@{ findings = $lowered; applied = @([pscustomobject]@{ checkId = 'air-gap-pattern.guard-isolation'; vaultId = '*'; reason = 'accepted for the test' }); rejected = @() }
            }
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; overrides = @($override) }
            Should -Invoke Resolve-PostureOverride -Times 1 -Exactly -ParameterFilter { @($Findings).Count -eq 1 -and $Findings[0].id -ceq 'air-gap-pattern.guard-isolation' -and @($Overrides).Count -eq 1 -and $Overrides[0].checkId -ceq 'air-gap-pattern.guard-isolation' }
            @(Get-Finding -Result $result -Check 'guard-isolation')[0].severity | Should -BeExactly 'info'
            $artifact = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $script:Context.ArtifactsDir 'posture' 'air-gap-pattern.json') -Raw)
            @($artifact.overrides).Count | Should -Be 1
            $artifact.overrides[0].checkId | Should -BeExactly 'air-gap-pattern.guard-isolation'
        }

        It 'a rejected override comes back as the override-invalid finding that the function adds, and the module keeps it' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            Mock Resolve-PostureOverride {
                $extra = [pscustomobject]@{ id = 'override-invalid'; severity = 'medium'; category = 'posture'; title = 'override-invalid: expired'; remediation = 'Renew or remove the override.' }
                [pscustomobject]@{ findings = @(@($Findings) + @($extra)); applied = @(); rejected = @([pscustomobject]@{ checkId = 'air-gap-pattern.guard-isolation'; vaultId = '*'; reason = 'expired' }) }
            }
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; overrides = @(@{ checkId = 'air-gap-pattern.guard-isolation'; vaultId = '*' }) }
            (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'air-gap-pattern.guard-isolation,override-invalid'
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        }

        It 'without Options.overrides, or with an empty list, Resolve-PostureOverride is not called' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $null = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false }
            $null = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; overrides = @() }
            Should -Invoke Resolve-PostureOverride -Times 0 -Exactly
        }

        It 'a throw of Resolve-PostureOverride is unavailable(engine-error)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            Mock Resolve-PostureOverride { throw 'boom' }
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; overrides = @(@{ checkId = 'x' }) }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }
    }

    Context 'the artifact posture/air-gap-pattern.json' {
        It 'is written under the artifacts directory, once, with the members of the module artifact and the vaults of the scope' {
            $vault = Get-TestVault -Name 'rsv-guard-same'
            Register-TestVault -Vault $vault
            $context = New-TestContext
            $result = Invoke-Module -Context $context -Options @{ useTwinContext = $false }
            $path = Join-Path $context.ArtifactsDir 'posture' 'air-gap-pattern.json'
            Test-Path -LiteralPath $path -PathType Leaf | Should -BeTrue
            @(Get-ChildItem -LiteralPath $context.ArtifactsDir -Recurse -File).Count | Should -Be 1
            $artifactText = Get-Content -LiteralPath $path -Raw
            $artifact = ConvertFrom-Json -InputObject $artifactText
            (@($artifact.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'checkedAt,coverage,findings,moduleId,overrides,vaults'
            $artifact.moduleId | Should -BeExactly 'air-gap-pattern'
            $artifactText | Should -Match '"checkedAt":\s*"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"' -Because 'ConvertFrom-Json turns the instant into a DateTime, so the text is what states the form'
            @($artifact.findings).Count | Should -Be 1
            $artifact.findings[0].id | Should -BeExactly 'air-gap-pattern.guard-isolation'
            $artifact.coverage.state | Should -BeExactly $result.coverage.state
            @($artifact.overrides).Count | Should -Be 0
            @($artifact.vaults).Count | Should -Be 1
            (@($artifact.vaults[0].PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'id,type' -Because 'the module owns no vault fact'
            $artifact.vaults[0].id | Should -BeExactly $vault.id
            $artifact.vaults[0].type | Should -BeExactly 'Microsoft.RecoveryServices/vaults'
        }

        It 'is written for a not-applicable result too, with no vault' {
            $context = New-TestContext -Manifest (New-ProviderManifest -Source @{ backupProvider = 'restic' })
            $null = Invoke-Module -Context $context -Options @{}
            $artifact = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'air-gap-pattern.json') -Raw)
            $artifact.coverage.state | Should -BeExactly 'not-applicable'
            @($artifact.vaults).Count | Should -Be 0
        }

        It 'is not written when the module answers -Preflight' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $context = New-TestContext
            $null = Invoke-Module -Context $context -Options @{} -Preflight
            Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
        }

        It 'a missing artifacts directory that cannot be created does not stop the module (the result is still returned)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $blocker = Join-Path $TestDrive 'a-file-in-the-way'
            [System.IO.File]::WriteAllText($blocker, 'x')
            $context = New-TestContext
            $context.ArtifactsDir = Join-Path $blocker 'artifacts'
            $result = Invoke-Module -Context $context -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete'
        }

        It 'writes nothing outside the artifacts directory (the whole of TestDrive holds the one file)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName })
            $context = New-TestContext
            $null = Invoke-Module -Context $context -Options @{}
            $new = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName } | Where-Object { $_ -notin $before })
            $new.Count | Should -Be 1
            $new[0] | Should -BeExactly (Join-Path $context.ArtifactsDir 'posture' 'air-gap-pattern.json')
        }
    }

    Context '-Preflight' {
        It 'answers rows of the documented shape with no side effect, and the prerequisite row passes when a vault is found' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-guard-same')
            $context = New-TestContext
            $rows = Invoke-Module -Context $context -Options @{} -Preflight
            $rows.Count | Should -BeGreaterThan 0
            foreach ($row in $rows) {
                (@($row.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'id,kind,message,ok'
                $row.id | Should -Match '\A[a-z0-9][a-z0-9-]{0,63}\z'
                $row.ok | Should -BeOfType [bool]
                $row.kind | Should -Not -BeNullOrEmpty
                $row.message | Should -BeOfType [string]
            }
            @($rows | Where-Object { -not $_.ok }).Count | Should -Be 0
            Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
            $script:Az.Calls.Count | Should -Be 0 -Because 'the preflight reads the facts through Get-VaultFacts and makes no call of its own'
        }

        It 'fails the row no-vaults-found when the facts hold no vault, and that is the id that the orchestrator keeps' {
            $rows = Invoke-Module -Context (New-TestContext) -Options @{} -Preflight
            $failing = @($rows | Where-Object { -not $_.ok })
            $failing.Count | Should -Be 1
            $failing[0].id | Should -BeExactly 'no-vaults-found'
            $failing[0].kind | Should -BeExactly 'rbac'
        }

        It 'does not fail for a manifest whose provider is not azure-backup (the run reports not-applicable) and does not read the facts' {
            $rows = Invoke-Module -Context (New-TestContext -Manifest (New-ProviderManifest -Source @{ backupProvider = 'restic' })) -Options @{} -Preflight
            @($rows | Where-Object { -not $_.ok }).Count | Should -Be 0
            Should -Invoke Get-VaultFacts -Times 0 -Exactly
        }

        It 'does not throw and does not fail when the facts cannot be read: the run gives its own honest result' {
            Mock Get-VaultFacts { throw 'the vault read failed' }
            $rows = Invoke-Module -Context (New-TestContext) -Options @{} -Preflight
            @($rows | Where-Object { -not $_.ok }).Count | Should -Be 0
        }

        It 'lets a ScanDeadlineExceeded through (the orchestrator maps it to unavailable(timeout))' {
            Mock Get-VaultFacts { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext) -Options @{} -Preflight } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }
    }

    Context 'the descriptor' {
        BeforeAll {
            $script:Descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json
            $script:DescriptorText = Get-Content -LiteralPath $script:DescriptorPath -Raw
            $script:SchemaText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json') -Raw
            $script:OptionSchemaText = ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 30
        }

        It 'validates against the stage-module descriptor schema' {
            (Test-Json -Json $script:DescriptorText -Schema $script:SchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
        }

        It 'is the descriptor of this module: id, stage, class, tier, maturity, status, weight, native, parity, appliesTo, verdictSource, script' {
            $script:Descriptor.id | Should -BeExactly 'air-gap-pattern'
            $script:Descriptor.stage | Should -BeExactly 'protect'
            $script:Descriptor.class | Should -BeExactly 'protection-posture'
            $script:Descriptor.tier | Should -BeExactly 'P2'
            $script:Descriptor.maturity | Should -BeExactly 'ga'
            $script:Descriptor.status | Should -BeExactly 'in-development'
            $script:Descriptor.weight | Should -Be 0
            $script:Descriptor.native | Should -BeTrue
            (@($script:Descriptor.parity) -join ',') | Should -BeExactly 'NATIVE'
            $script:Descriptor.group | Should -BeExactly 'protection-posture'
            (@($script:Descriptor.appliesTo) -join ',') | Should -BeExactly 'environment' -Because 'a posture module judges an environment, as defender-posture and isolation-proof do'
            $script:Descriptor.verdictSource | Should -BeExactly 'control-plane' -Because 'the verdict is computed from configuration, as defender-posture does'
            $script:Descriptor.displayName | Should -Not -BeNullOrEmpty
            $script:Descriptor.implementation.script | Should -BeExactly 'air-gap-pattern.ps1'
            Test-Path -LiteralPath (Join-Path (Split-Path -Parent $script:ScriptPath) $script:Descriptor.implementation.script) -PathType Leaf | Should -BeTrue
            (Split-Path -Leaf $script:DescriptorPath) | Should -BeExactly ($script:Descriptor.id + '.json')
        }

        It 'is enabled only for forensic and the two recovery twins, disabled for the validation twin and for analytics, advisory everywhere and required nowhere' {
            $byType = $script:Descriptor.defaults.byCellType
            (@($byType.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
            $enabled = @($byType.PSObject.Properties | Where-Object { $_.Value.enabled } | ForEach-Object { $_.Name } | Sort-Object)
            ($enabled -join ',') | Should -BeExactly 'forensic,recovery-twin-ephemeral,recovery-twin-persistent'
            foreach ($type in $byType.PSObject.Properties) {
                $type.Value.mode | Should -BeExactly 'advisory' -Because $type.Name
                $type.Value.required | Should -BeFalse -Because $type.Name
            }
        }

        It 'has the roles that the descriptor names: Backup Reader on the vault, Reader on the subscription and Reader on the storage account, nothing that writes, and no custom role' {
            $roles = @($script:Descriptor.identityRoles)
            $roles.Count | Should -Be 3
            (($roles | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.name, $_.scope }) -join ',') | Should -BeExactly 'builtin|Backup Reader|vault,builtin|Reader|subscription,builtin|Reader|storage'
            foreach ($role in $roles) { $role.PSObject.Properties.Name | Should -Not -Contain 'actions' }
        }

        It 'costs nothing, contacts no host beyond the runner baseline and retires nothing; its documents are S05, S07 and S12' {
            $script:Descriptor.billing.model | Should -BeExactly 'none'
            @($script:Descriptor.egress).Count | Should -Be 0
            @($script:Descriptor.retires).Count | Should -Be 0
            (@($script:Descriptor.docs) -join ',') | Should -BeExactly 'S05,S07,S12'
        }

        It 'declares the option defaults intents [], maxItems 50, useTwinContext true and overrides [], and no default evidence account' {
            $defaults = $script:Descriptor.options.defaults
            (@($defaults.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'intents,maxItems,overrides,useTwinContext'
            @($defaults.intents).Count | Should -Be 0
            $defaults.maxItems | Should -Be 50
            $defaults.useTwinContext | Should -BeTrue
            @($defaults.overrides).Count | Should -Be 0
        }

        It 'has a closed options schema with the five options of the descriptor (useTwinContext; evidenceStorageAccountId) and the six members of an override' {
            $schema = $script:Descriptor.options.schema
            $schema.additionalProperties | Should -BeFalse
            (@($schema.properties.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'evidenceStorageAccountId,intents,maxItems,overrides,useTwinContext'
            $schema.properties.overrides.maxItems | Should -Be 50
            $schema.properties.overrides.items.additionalProperties | Should -BeFalse
            (@($schema.properties.overrides.items.properties.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'approvedAtUtc,approvedBy,checkId,expiresUtc,reason,vaultId'
            $schema.properties.maxItems.minimum | Should -Be 1
            $schema.properties.maxItems.maximum | Should -Be 500
            $schema.properties.useTwinContext.type | Should -BeExactly 'boolean'
            $schema.properties.evidenceStorageAccountId.type | Should -BeExactly 'string'
        }

        It 'accepts its own defaults and the documented examples, and refuses an unknown option, a bad bound, a text for a boolean, a bad evidence account and 51 overrides' {
            $account = $script:AccountId
            $valid = @(
                '{}'
                (ConvertTo-Json -InputObject $script:Descriptor.options.defaults -Depth 10 -Compress)
                ('{"evidenceStorageAccountId":"' + $account + '","useTwinContext":false,"maxItems":500}')
                '{"intents":["cross-region","zonal"]}'
                '{"overrides":[{"checkId":"air-gap-pattern.drill-isolation","vaultId":"*","reason":"r","approvedBy":"p","approvedAtUtc":"2026-11-09T00:00:00Z","expiresUtc":"2026-12-01T00:00:00Z"}]}'
            )
            foreach ($text in $valid) { (Test-Json -Json $text -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue -Because $text }
            $fifty1 = '{"overrides":[' + ((1..51 | ForEach-Object { '{}' }) -join ',') + ']}'
            $invalid = @(
                '{"bogus":1}'
                '{"maxItems":0}'
                '{"maxItems":501}'
                '{"intents":["bogus"]}'
                '{"intents":["zonal","zonal"]}'
                '{"useTwinContext":"true"}'
                '{"evidenceStorageAccountId":"not-an-id"}'
                '{"evidenceStorageAccountId":5}'
                ('{"evidenceStorageAccountId":"' + $account + '/blobServices/default"}')
                ('{"evidenceStorageAccountId":"' + $account.Replace('stevidence001', 'st') + '"}')
                '{"overrides":[{"checkId":"x","unknown":1}]}'
                $fifty1
            )
            foreach ($text in $invalid) { (Test-Json -Json $text -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue) | Should -BeFalse -Because $text.Substring(0, [Math]::Min(60, $text.Length)) }
        }

        It 'lists the reasons that the module returned in these tests among its prerequisite ids, its reasons and the canonical ones, and every reason that it can return' {
            $registry = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json') -Raw | ConvertFrom-Json
            $listed = @(@($script:Descriptor.prerequisites | ForEach-Object { $_.id }) + @($script:Descriptor.reasons) + @($registry.unavailableReasons))
            foreach ($reason in $script:ReasonsSeen) { $listed | Should -Contain $reason -Because "the module returned the reason '$reason'" }
            foreach ($reason in @('no-vaults-found', 'provider-not-azure-backup', 'vault-limit', 'baseline-invalid', 'rbac', 'customer-config', 'timeout', 'engine-error')) {
                $listed | Should -Contain $reason -Because "the module can return the reason '$reason'"
            }
            @($script:Descriptor.reasons | Where-Object { $_ -cin @($registry.unavailableReasons) }).Count | Should -Be 0 -Because 'the descriptor lists only the reasons beyond the canonical ones'
        }

        It 'lists the prerequisite no-vaults-found, which the preflight row uses as its id' {
            (@($script:Descriptor.prerequisites | ForEach-Object { '{0}|{1}' -f $_.id, $_.kind }) -join ',') | Should -BeExactly 'no-vaults-found|rbac'
        }
    }
}

# The module against the real library: the real Get-VaultFacts reads the vaults and their Resource Guard proxy lists from a fake Resource Graph and a fake
# ARM, the real Read-PostureBaseline reads the real baseline, the real New-PostureFinding and Resolve-PostureOverride build and judge the findings, and the artifact is checked
# against the real posture-module-artifact.schema.json and read by the real reader of Get-ProtectionPosture. The doubles of the Describe above are what the other tests run
# against; this one keeps them equal to the real functions.
Describe 'air-gap-pattern against the real library' {

    BeforeAll {
        # The stubs go and the real modules come: the module resolves each shared function by name and imports its library only when no function of that name exists.
        Uninstall-PostureStubs -State $script:Stubs
        Import-Module (Join-Path $script:LibRoot 'VaultFacts.psm1')
        Import-Module (Join-Path $script:LibRoot 'ProtectionPosture.psm1')
        $script:World.RealRouter = New-PostureRealRouter -World $script:World
        $script:World.SubscriptionReply = New-PostureSubscriptionReply
        $script:RealBaselinePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'posture-baselines' 'forge-protection-baseline.json'

        # The context of a run in the subscription of the vault, with the placeholder source group, so that the real Get-VaultFacts reads every vault of that subscription.
        function New-RealContext {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param([object]$Manifest)
            $arguments = @{ SubscriptionName = 'vault'; SourceGroup = 'posture-scope' }
            if ($PSBoundParameters.ContainsKey('Manifest')) { $arguments['Manifest'] = $Manifest }
            New-TestContext @arguments
        }

        function Get-RealInstant {
            [CmdletBinding()]
            [OutputType([string])]
            param([int]$Days)
            [datetime]::UtcNow.AddDays($Days).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
        }
    }

    BeforeEach {
        $script:World.Vaults.Clear()
        $script:World.ArgReply.Clear()
        $script:World.ContainerReply.Clear()
        $script:World.OnGraph = $null
        $script:World.VaultRow.Clear()
        $script:World.ProxyReply.Clear()
        $script:World.VaultListReply = New-PostureGraphReply -Row @()
        $script:Az.Calls.Clear()
        $script:Az.Violations.Clear()
        $script:Az.Unanswered.Clear()
    }

    AfterEach {
        $script:Az.Violations.Count | Should -Be 0 -Because 'the fake az saw only arguments that the Windows shim passes safely'
        $script:Az.Unanswered.Count | Should -Be 0 -Because ('every call that the module and the real library made had an answer; the unanswered were: ' + ($script:Az.Unanswered -join ' | '))
    }

    AfterAll {
        $script:World.RealRouter = $null
        $script:World.SubscriptionReply = $null
    }

    Context 'guard-isolation, from the proxy list that the real Get-VaultFacts reads' {
        It '<Label>' -ForEach $script:RealGuardCase {
            Register-RealVault -Vault (Get-TestVault -Name $Vault)
            $result = Invoke-Module -Context (New-RealContext) -Options @{ useTwinContext = $false }
            if ($Reason) { Assert-Result -Result $result -State $State -Reason $Reason -Scope @{ total = $Total; inspected = $Inspected; failed = $Failed } }
            else { Assert-Result -Result $result -State $State -Scope @{ total = $Total; inspected = $Inspected; failed = $Failed } }
            $found = @(Get-Finding -Result $result -Check 'guard-isolation')
            if ($Finding) {
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly $Severity
                $found[0].category | Should -BeExactly 'posture'
                $found[0].resourceRef | Should -BeExactly $script:World.Vaults[0].id
                $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'air-gap-pattern.guard-isolation' -Detail $Detail)
            }
            else { $found.Count | Should -Be 0 }
            @(Get-Finding -Result $result).Count | Should -Be $found.Count -Because 'no other check has an intent here'
        }
    }

    Context 'the findings of the real New-PostureFinding' {
        It 'the guard finding has the severity, category, title, remediation and resourceRef that the real function gives, and the double of the tests gives the same finding' {
            $vault = Get-TestVault -Name 'rsv-guard-same'
            Register-RealVault -Vault $vault
            $result = Invoke-Module -Context (New-RealContext) -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
            $found = @(Get-Finding -Result $result -Check 'guard-isolation')
            $found.Count | Should -Be 1
            $real = New-PostureFinding -Check 'air-gap-pattern.guard-isolation' -Vault $vault -Baseline (Read-PostureBaseline -Path $script:RealBaselinePath)
            $double = New-PostureFindingDouble -Check 'air-gap-pattern.guard-isolation' -Vault $vault -Baseline $script:Baseline
            (@($found[0].PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,severity,category,title,resourceRef,remediation'
            foreach ($member in @('id', 'severity', 'category', 'title', 'resourceRef', 'remediation')) {
                $found[0].$member | Should -BeExactly $real.$member -Because "the member $member of the finding is the one of the real New-PostureFinding"
                $double.$member | Should -BeExactly $real.$member -Because "the member $member of the double of the tests is the one of the real New-PostureFinding"
            }
            $found[0].resourceRef | Should -BeExactly $vault.id
        }

        It 'the evidence finding has the id of the evidence storage account as its resourceRef: the real New-PostureFinding reads only the id of the object it is given' {
            Register-RealVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            Register-Evidence -List 'none-protected'
            $result = Invoke-Module -Context (New-RealContext) -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
            $found = @(Get-Finding -Result $result -Check 'evidence-immutability')
            $found.Count | Should -Be 1
            $detail = 'none of 2 container(s) has a policy, versioning or legal hold'
            $real = New-PostureFinding -Check 'air-gap-pattern.evidence-immutability' -Vault ([pscustomobject]@{ id = $script:AccountId }) -Baseline (Read-PostureBaseline -Path $script:RealBaselinePath) -Detail $detail
            $double = New-PostureFindingDouble -Check 'air-gap-pattern.evidence-immutability' -Vault ([pscustomobject]@{ id = $script:AccountId }) -Baseline $script:Baseline -Detail $detail
            foreach ($member in @('id', 'severity', 'category', 'title', 'resourceRef', 'remediation')) {
                $found[0].$member | Should -BeExactly $real.$member -Because "the member $member of the finding is the one of the real New-PostureFinding"
                $double.$member | Should -BeExactly $real.$member -Because "the member $member of the double of the tests is the one of the real New-PostureFinding"
            }
            $found[0].resourceRef | Should -BeExactly $script:AccountId
            $found[0].severity | Should -BeExactly 'medium'
        }
    }

    Context 'the artifact against the real schema of the module artifact and the real reader of Get-ProtectionPosture' {
        It '<Label> writes an artifact that is valid under the closed schema, is read by the real reader, and holds no item name, key address or tenant' -ForEach $script:RealArtifactCase {
            $options = @{ useTwinContext = $false }
            if ($Kind -ceq 'complete') {
                $vault = Get-TestVault -Name 'rsv-guard-same'
                Register-RealVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'vault')
                Register-Evidence -List 'none-protected'
                $options['evidenceStorageAccountId'] = $script:AccountId
            }
            elseif ($Kind -ceq 'partial') {
                Register-RealVault -Vault (Get-TestVault -Name 'rsv-guard-same')
                Register-Evidence -List 'server-error'
                $options['evidenceStorageAccountId'] = $script:AccountId
            }
            $context = if ($Kind -ceq 'not-applicable') { New-RealContext -Manifest (New-ProviderManifest -Source @{ backupProvider = 'restic' }) } else { New-RealContext }
            $result = Invoke-Module -Context $context -Options $options
            $result.coverage.state | Should -BeExactly $Kind
            if ($Kind -ceq 'complete') {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 3; inspected = 3; failed = 0 }
                (@(Get-Finding -Result $result | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'air-gap-pattern.vault-isolation,air-gap-pattern.guard-isolation,air-gap-pattern.evidence-immutability'
            }
            if ($Kind -ceq 'partial') { Assert-Result -Result $result -State 'partial' -Reason 'engine-error' -Scope @{ total = 2; inspected = 1; failed = 1 } }
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'air-gap-pattern.json') -Raw
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
            $read = & (Get-Module -Name ProtectionPosture) { param($directory) Read-ModuleArtifact -ArtifactsDir $directory -ModuleId 'air-gap-pattern' } $context.ArtifactsDir
            $read.coverage.state | Should -BeExactly $Kind
            $artifactText | Should -Not -Match 'vm-example|keyUri|vault\.azure\.net' -Because 'no item name and no key address'
            [regex]::Matches($artifactText, '(?<!/subscriptions/)[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}').Count | Should -Be 0 -Because 'no GUID but the subscription of an id (so no tenant or object id)'
        }
    }

    Context 'the real Resolve-PostureOverride' {
        It 'an override of every vault (*) lowers the evidence finding to info, and the applied override is in the artifact and valid under the real schema' {
            Register-RealVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            Register-Evidence -List 'none-protected'
            $override = @{ checkId = 'air-gap-pattern.evidence-immutability'; vaultId = '*'; reason = 'accepted until the evidence account is replaced'; approvedBy = 'owner'; approvedAtUtc = (Get-RealInstant -Days -1); expiresUtc = (Get-RealInstant -Days 30) }
            $context = New-RealContext
            $result = Invoke-Module -Context $context -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId; overrides = @($override) }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            $found = @(Get-Finding -Result $result -Check 'evidence-immutability')
            $found.Count | Should -Be 1
            $found[0].severity | Should -BeExactly 'info'
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'air-gap-pattern.json') -Raw
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
            $artifact = ConvertFrom-Json -InputObject $artifactText
            @($artifact.overrides).Count | Should -Be 1
            $artifact.overrides[0].checkId | Should -BeExactly 'air-gap-pattern.evidence-immutability'
            $artifact.overrides[0].vaultId | Should -BeExactly '*'
            $artifact.overrides[0].lowered | Should -Be 1
        }

        It 'an override that names the evidence storage account is rejected as bad-vault (a vault id is the only id that names a vault), so the finding stays medium and the finding override-invalid is added' {
            Register-RealVault -Vault (Get-TestVault -Name 'rsv-guard-none')
            Register-Evidence -List 'none-protected'
            $override = @{ checkId = 'air-gap-pattern.evidence-immutability'; vaultId = $script:AccountId; reason = 'accepted until the evidence account is replaced'; approvedBy = 'owner'; approvedAtUtc = (Get-RealInstant -Days -1); expiresUtc = (Get-RealInstant -Days 30) }
            $context = New-RealContext
            $result = Invoke-Module -Context $context -Options @{ useTwinContext = $false; evidenceStorageAccountId = $script:AccountId; overrides = @($override) }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'air-gap-pattern.evidence-immutability,override-invalid'
            @(Get-Finding -Result $result -Check 'evidence-immutability')[0].severity | Should -BeExactly 'medium'
            $invalid = @($result.findings | Where-Object { $_.id -ceq 'override-invalid' })[0]
            $invalid.severity | Should -BeExactly 'medium'
            $invalid.title | Should -BeExactly 'An override is not valid: bad-vault'
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'air-gap-pattern.json') -Raw
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
            @((ConvertFrom-Json -InputObject $artifactText).overrides).Count | Should -Be 0
        }

        It 'an override of a vault that the findings do not name lowers nothing and is in neither list' {
            $vault = Get-TestVault -Name 'rsv-guard-same'
            Register-RealVault -Vault $vault
            $other = New-PostureTestResourceId -Kind rsv -Name 'rsv-another' -Subscription $script:Sub['vault']
            $override = @{ checkId = 'air-gap-pattern.guard-isolation'; vaultId = $other; reason = 'accepted until the vault is replaced'; approvedBy = 'owner'; approvedAtUtc = (Get-RealInstant -Days -1); expiresUtc = (Get-RealInstant -Days 30) }
            $context = New-RealContext
            $result = Invoke-Module -Context $context -Options @{ useTwinContext = $false; overrides = @($override) }
            @(Get-Finding -Result $result -Check 'guard-isolation')[0].severity | Should -BeExactly 'medium'
            @((ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'air-gap-pattern.json') -Raw)).overrides).Count | Should -Be 0
        }
    }
}
