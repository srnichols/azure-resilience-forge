#Requires -Version 7.4
#Requires -Modules Pester

# the stage module restore-readiness (contracts: the stage-result contract, the stage-descriptor contract and the posture report).
# What it guards, case by case:
#   - intents come from the StageContext and from Options.intents and never from a guess: a cross-region intent when the twin Region differs from the
#     vault's location, a cross-subscription intent when the twin's subscription differs from the protected item's source subscription, a zonal intent
#     only from Options.intents; with useTwinContext false nothing comes from Context.Twin; no intent makes a check not-applicable, which leaves
#     it out of the coverage denominator;
#   - the four checks (cross-region, cross-subscription, zonal, vault-tier) for every value of the vault facts and of the recovery points, with the
#     vault-tier prerequisite, a PermanentlyDisabled setting (high and irreversible), an ADE-encrypted VM, a point of a VM on unmanaged disks (isManagedVirtualMachine
#     false; a member that is absent or not a boolean says nothing) and a snapshot-tier-only item; CMK-encrypted disks cannot be seen in a recovery point;
#   - an intent with no readable vault, a denied read, a failed read, a list that is cut, a tier that the answer does not state: never a pass;
#   - the cap of Options.maxItems recovery-point reads and the skipped count; the vault limit of Get-VaultFacts; the deadline;
#   - the module reads only (every call that the fake az records is a GET or a query POST of Resource Graph), carries no name or id of an item in a
#     finding, applies Resolve-PostureOverride to its findings when Options.overrides is present and writes posture/restore-readiness.json;
#   - the provider gate (a manifest whose backup provider is not azure-backup is not-applicable), the option checks, the preflight and the descriptor.
# Azure is a fake az (a global function that records every call, restored in AfterAll); the four shared functions (Get-VaultFacts, Read-PostureBaseline,
# New-PostureFinding, Resolve-PostureOverride) are the stubs of tests/protection-posture/_common.ps1, mocked per test, so the file runs without the real libraries.
# The last Describe runs the module against the real library: the real Get-VaultFacts reads the vaults from the fake az, the real New-PostureFinding,
# Resolve-PostureOverride and baseline give and judge the findings, and the artifact is checked against the real posture-module-artifact.schema.json and read by the real reader.
# The data is synthetic (tests/protection-posture/fixtures/restore-readiness); the observed vault has no protected item, so every item is made up.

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
        @{ Label = 'mabs'; Provider = 'mabs'; Applies = $false }
        @{ Label = 'restic'; Provider = 'restic'; Applies = $false }
        @{ Label = 'a partner'; Provider = 'partner:litware-backup'; Applies = $false }
        @{ Label = 'azure-backup in another letter case'; Provider = 'Azure-Backup'; Applies = $false }
        @{ Label = 'azure-backup with a trailing space'; Provider = 'azure-backup '; Applies = $false }
        @{ Label = 'azure-backup with a zero-width space'; Provider = "azure-backup$([char]0x200B)"; Applies = $false }
        @{ Label = 'azure-backup with a soft hyphen'; Provider = "azure-$([char]0x00AD)backup"; Applies = $false }
        @{ Label = 'an empty provider'; Provider = ''; Applies = $false }
    )

    # Options that the module refuses with unavailable(customer-config), before any read.
    $script:BadOptionCase = @(
        @{ Label = 'intents as a text'; Options = @{ intents = 'cross-region' } }
        @{ Label = 'an unknown intent'; Options = @{ intents = @('cross-region', 'bogus') } }
        @{ Label = 'an intent in another letter case'; Options = @{ intents = @('Cross-Region') } }
        @{ Label = 'an intent that is not a text'; Options = @{ intents = @(1) } }
        @{ Label = 'maxItems 0'; Options = @{ maxItems = 0 } }
        @{ Label = 'maxItems -1'; Options = @{ maxItems = -1 } }
        @{ Label = 'maxItems 501'; Options = @{ maxItems = 501 } }
        @{ Label = 'maxItems as a text'; Options = @{ maxItems = '7' } }
        @{ Label = 'maxItems with a fraction'; Options = @{ maxItems = 50.5 } }
        @{ Label = 'maxItems as a boolean'; Options = @{ maxItems = $true } }
        @{ Label = 'useTwinContext as a text'; Options = @{ useTwinContext = 'true' } }
        @{ Label = 'useTwinContext as a number'; Options = @{ useTwinContext = 1 } }
    )

    # The intent words are compared case-sensitively too: each word (documented in lower case) in upper case and with a capital letter is not an intent.
    $script:BadOptionCase = @($script:BadOptionCase) + @(
        foreach ($word in @('cross-region', 'cross-subscription', 'zonal')) {
            foreach ($written in @($word.ToUpperInvariant(), ($word.Substring(0, 1).ToUpperInvariant() + $word.Substring(1)))) {
                @{ Label = "the intent written '$written' (the word is $word)"; Options = @{ intents = @($written) } }
            }
        }
    )

    # Options that the module accepts: the bounds are inside.
    $script:GoodOptionCase = @(
        @{ Label = 'maxItems 1'; Options = @{ maxItems = 1 } }
        @{ Label = 'maxItems 500'; Options = @{ maxItems = 500 } }
        @{ Label = 'maxItems as a long'; Options = @{ maxItems = [long]7 } }
        @{ Label = 'all three intents'; Options = @{ intents = @('cross-region', 'cross-subscription', 'zonal') } }
        @{ Label = 'no intents'; Options = @{ intents = @() } }
        @{ Label = 'useTwinContext false'; Options = @{ useTwinContext = $false } }
        @{ Label = 'an option that the module does not know'; Options = @{ timeoutMinutes = 15 } }
    )

    # The cross-region check. A vault with no protected item is one unit of the scope, so a check with an intent has total 1.
    $script:CrossRegionCase = @(
        @{ Label = 'a geo-redundant vault with Cross Region Restore on passes'; Vault = 'rsv-geo-crr-on'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $false; State = 'complete'; Total = 1; Inspected = 1 }
        @{ Label = 'the observed vault (geo-redundant, Cross Region Restore Disabled) gives the finding'; Vault = 'rsv-lone'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Detail = 'Cross Region Restore Disabled, GeoRedundant; westus to eastus' }
        @{ Label = 'a locally redundant vault gives the finding'; Vault = 'rsv-lrs'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Detail = 'Cross Region Restore Disabled, LocallyRedundant; westus to eastus' }
        @{ Label = 'a non-geo vault with Cross Region Restore on gives the finding'; Vault = 'rsv-lrs-crr-on'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Detail = 'Cross Region Restore Enabled, LocallyRedundant; westus to eastus' }
        @{ Label = 'a zone-redundant vault with Cross Region Restore off gives the finding'; Vault = 'rsv-zrs'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Detail = 'Cross Region Restore Disabled, ZoneRedundant; westus to eastus' }
        @{ Label = 'a Backup vault with Cross Region Restore on passes'; Vault = 'bvault-geo-crr-on'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $false; State = 'complete'; Total = 1; Inspected = 1 }
        @{ Label = 'a Backup vault with Cross Region Restore off gives the finding'; Vault = 'bvault-geo-crr-off'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Detail = 'Cross Region Restore Disabled, GeoRedundant; westus to eastus' }
        @{ Label = 'a locally redundant Backup vault gives the finding'; Vault = 'bvault-lrs'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Detail = 'Cross Region Restore Disabled, LocallyRedundant; westus to eastus' }
        @{ Label = 'a vault whose facts are all Unknown is never a pass'; Vault = 'rsv-unknown'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $false; State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0 }
        @{ Label = 'Cross Region Restore on with an Unknown redundancy is not confirmed'; Vault = 'rsv-geo-crr-on-redundancy-unknown'; TwinRegion = 'eastus'; UseTwin = $true; Intents = @(); Finding = $false; State = 'unavailable'; Reason = 'engine-error'; Total = 1; Inspected = 0 }
        @{ Label = 'the same region gives no intent, so no finding and no unit'; Vault = 'rsv-lone'; TwinRegion = 'westus'; UseTwin = $true; Intents = @(); Finding = $false; State = 'complete'; Total = 0; Inspected = 0 }
        @{ Label = 'another region with useTwinContext false gives no intent'; Vault = 'rsv-lone'; TwinRegion = 'eastus'; UseTwin = $false; Intents = @(); Finding = $false; State = 'complete'; Total = 0; Inspected = 0 }
        @{ Label = 'the same region with the intent in Options.intents gives the finding'; Vault = 'rsv-lone'; TwinRegion = 'westus'; UseTwin = $false; Intents = @('cross-region'); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Detail = 'Cross Region Restore Disabled, GeoRedundant; vault in westus' }
        @{ Label = 'a region that differs in the number only (westus2) is another region'; Vault = 'rsv-lone'; TwinRegion = 'westus2'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Detail = 'Cross Region Restore Disabled, GeoRedundant; westus to westus2' }
        @{ Label = 'the portal spelling of a region is the same region (West US)'; Vault = 'rsv-lone'; TwinRegion = 'westus'; UseTwin = $true; Intents = @(); Finding = $false; State = 'complete'; Total = 0; Inspected = 0; Location = 'West US' }
        @{ Label = 'two long region names: the region part does not fit in 80 characters, so it is left out whole and counted, never cut in the middle'; Vault = 'rsv-lrs'; TwinRegion = 'australiasoutheast'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Location = 'germanywestcentral'; Detail = 'Cross Region Restore Disabled, LocallyRedundant; +1 more' }
        @{ Label = 'two region names that bring the detail to exactly 80 characters: it fits, whole'; Vault = 'rsv-lrs'; TwinRegion = 'japaneast'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Location = 'germanywestcentral'; Detail = 'Cross Region Restore Disabled, LocallyRedundant; germanywestcentral to japaneast' }
        @{ Label = 'two region names that bring the detail to 81 characters: the region part is left out whole and counted'; Vault = 'rsv-lrs'; TwinRegion = 'norwayeast'; UseTwin = $true; Intents = @(); Finding = $true; State = 'complete'; Total = 1; Inspected = 1; Location = 'germanywestcentral'; Detail = 'Cross Region Restore Disabled, LocallyRedundant; +1 more' }
    )

    # The cross-subscription and vault-tier checks over one protected item. Source is the subscription of the VM that the item protects (workload,
    # vault, twin, other); the twin is the subscription of the run; Points names a recovery point list of fixtures/restore-readiness/recovery-points.json.
    $script:ItemCase = @(
        @{ Label = 'a vault-tier point, another subscription, the setting Enabled: ready'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'vault-and-snapshot'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'a vault-tier point, another subscription, the setting Disabled: high'; Vault = 'rsv-geo-csr-off'; Source = 'workload'; Points = 'vault-only'; Twin = 'twin'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = 'Disabled; 1 of 1 need it' }
        @{ Label = 'a vault-tier point, another subscription, the setting PermanentlyDisabled: high and irreversible'; Vault = 'rsv-geo-csr-permanent'; Source = 'workload'; Points = 'vault-only'; Twin = 'twin'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = 'permanently disabled (irreversible); 1 of 1 need it' }
        @{ Label = 'snapshot-tier points only: both the cross-subscription and the vault-tier checks fail'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'snapshot-only'; Twin = 'twin'; Cross = $true; Tier = $true; Total = 1; Inspected = 1; Detail = '1 of 1 snapshot-only'; TierDetail = '1 of 1 item(s) have no vault-tier recovery point' }
        @{ Label = 'a point whose vault tier is not Valid is a snapshot-only item'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'hardened-not-valid'; Twin = 'twin'; Cross = $true; Tier = $true; Total = 1; Inspected = 1; Detail = '1 of 1 snapshot-only'; TierDetail = '1 of 1 item(s) have no vault-tier recovery point' }
        @{ Label = 'an archive-tier point counts as a vault-tier point'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'archive-only'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'a twin in the vault subscription accepts a vault-tier point with the setting Disabled'; Vault = 'rsv-geo-csr-off'; Source = 'workload'; Points = 'vault-only'; Twin = 'vault'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'a twin in the vault subscription still refuses snapshot-tier points'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'snapshot-only'; Twin = 'vault'; Cross = $true; Tier = $true; Total = 1; Inspected = 1; Detail = '1 of 1 snapshot-only'; TierDetail = '1 of 1 item(s) have no vault-tier recovery point' }
        @{ Label = 'a twin in the subscription of the VM gives no cross-subscription intent'; Vault = 'rsv-geo-csr-off'; Source = 'twin'; Points = 'snapshot-only'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 0; Inspected = 0 }
        @{ Label = 'an ADE-encrypted VM (isSourceVMEncrypted true) is high with the exclusion text'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'encrypted-vault'; Twin = 'twin'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = '1 of 1 encrypted (ADE)' }
        @{ Label = 'the newest point decides the encryption (the newest is encrypted)'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'encrypted-newest'; Twin = 'twin'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = '1 of 1 encrypted (ADE)' }
        @{ Label = 'the newest point decides the encryption (an older one is encrypted)'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'encrypted-oldest'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'an item with no recovery point fails the vault-tier check only'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'none'; Twin = 'twin'; Cross = $false; Tier = $true; Total = 1; Inspected = 1; TierDetail = '1 of 1 item(s) have no vault-tier recovery point' }
        @{ Label = 'a list that is continued, with a vault-tier point on the first page, is conclusive'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'continued-vault'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'a point of a VM on unmanaged disks (isManagedVirtualMachine false) is high with the exclusion text'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'unmanaged-vault'; Twin = 'twin'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = '1 of 1 on unmanaged disks' }
        @{ Label = 'a point of a VM on managed disks (isManagedVirtualMachine true) is ready'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'managed-vault'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'a point that does not carry isManagedVirtualMachine says nothing: the member may be absent, so it is no finding and no failed unit'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'vault-only'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'an isManagedVirtualMachine that is the text false is not a boolean: it says nothing'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'managed-text-false'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'an isManagedVirtualMachine that is the number 0 is not a boolean: it says nothing'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'managed-number-zero'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'an isManagedVirtualMachine that is null is not a boolean: it says nothing'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'managed-null'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'the newest point decides the managed flag (the newest is on unmanaged disks)'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'unmanaged-newest'; Twin = 'twin'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = '1 of 1 on unmanaged disks' }
        @{ Label = 'the newest point decides the managed flag (an older one is on unmanaged disks)'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'unmanaged-oldest'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 1; Inspected = 1 }
        @{ Label = 'a VM that is ADE-encrypted and on unmanaged disks is one finding that holds both exclusions, the encryption first'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'unmanaged-encrypted'; Twin = 'twin'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = '1 of 1 encrypted (ADE); 1 of 1 on unmanaged disks' }
        @{ Label = 'snapshot-tier points of a VM on unmanaged disks: one cross-subscription finding with both conditions, and the vault-tier finding'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'unmanaged-snapshot'; Twin = 'twin'; Cross = $true; Tier = $true; Total = 1; Inspected = 1; Detail = '1 of 1 snapshot-only; 1 of 1 on unmanaged disks'; TierDetail = '1 of 1 item(s) have no vault-tier recovery point' }
        @{ Label = 'a point on unmanaged disks does not need the setting: with the setting Disabled the finding names the disks only'; Vault = 'rsv-geo-csr-off'; Source = 'workload'; Points = 'unmanaged-vault'; Twin = 'twin'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = '1 of 1 on unmanaged disks' }
        @{ Label = 'a point on unmanaged disks does not need the setting: with the setting PermanentlyDisabled the finding names the disks only'; Vault = 'rsv-geo-csr-permanent'; Source = 'workload'; Points = 'unmanaged-vault'; Twin = 'twin'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = '1 of 1 on unmanaged disks' }
        @{ Label = 'a twin in the vault subscription still refuses a point on unmanaged disks, as it refuses an ADE-encrypted VM'; Vault = 'rsv-geo-crr-on'; Source = 'workload'; Points = 'unmanaged-vault'; Twin = 'vault'; Cross = $true; Tier = $false; Total = 1; Inspected = 1; Detail = '1 of 1 on unmanaged disks' }
        @{ Label = 'a twin in the subscription of the VM gives no cross-subscription intent, so a point on unmanaged disks gives no finding'; Vault = 'rsv-geo-crr-on'; Source = 'twin'; Points = 'unmanaged-vault'; Twin = 'twin'; Cross = $false; Tier = $false; Total = 0; Inspected = 0 }
    )

    # An item whose answer cannot be read: the item is a failed unit, never a pass.
    $script:UnreadableItemCase = @(
        @{ Label = 'a denied read (403)'; Points = 'forbidden'; State = 'unavailable'; Reason = 'rbac' }
        @{ Label = 'a server error (500)'; Points = 'server-error'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'an answer that is not JSON'; Points = 'not-json'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'a list that is continued with no vault-tier point on the first page'; Points = 'continued-snapshot'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'a tier word that the module does not know'; Points = 'tier-unknown'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'points that carry no tier at all'; Points = 'tier-absent'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'points that do not say whether the VM is encrypted'; Points = 'encryption-absent'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'an encryption flag that is the text true, which is not a boolean'; Points = 'encryption-text-true'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'an encryption flag that is the text false, which is not a boolean'; Points = 'encryption-text-false'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'an encryption flag that is the number 1, which is not a boolean'; Points = 'encryption-number-one'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'an encryption flag that is the number 0, which is not a boolean'; Points = 'encryption-number-zero'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Label = 'an encryption flag that is null, which is not a boolean'; Points = 'encryption-null'; State = 'unavailable'; Reason = 'engine-error' }
    )

    # The zonal check, always from Options.intents. Points names the list of the one item (none: the vault holds no item).
    $script:ZonalCase = @(
        @{ Label = 'a zone-redundant vault with a vault-tier item passes'; Vault = 'rsv-zrs'; Points = 'vault-only'; Finding = $false }
        @{ Label = 'a vault with Cross Region Restore on passes'; Vault = 'rsv-geo-crr-on'; Points = 'vault-only'; Finding = $false }
        @{ Label = 'a vault that is neither zone-redundant nor enabled for Cross Region Restore gives the finding'; Vault = 'rsv-lone'; Points = 'vault-only'; Finding = $true; Detail = 'GeoRedundant, Cross Region Restore Disabled' }
        @{ Label = 'a locally redundant vault gives the finding'; Vault = 'rsv-lrs'; Points = 'vault-only'; Finding = $true; Detail = 'LocallyRedundant, Cross Region Restore Disabled' }
        @{ Label = 'a zone-redundant vault with snapshot-tier points only gives the finding'; Vault = 'rsv-zrs'; Points = 'snapshot-only'; Finding = $true; Detail = '1 of 1 snapshot-only' }
        @{ Label = 'a zone-redundant vault with an encrypted VM gives the finding'; Vault = 'rsv-zrs'; Points = 'encrypted-vault'; Finding = $true; Detail = '1 of 1 encrypted' }
        @{ Label = 'a zone-redundant vault with a vault-tier point of a VM on unmanaged disks passes: unmanaged disks exclude a restore from Cross Subscription Restore and are no reason for the zonal check'; Vault = 'rsv-zrs'; Points = 'unmanaged-vault'; Finding = $false }
        @{ Label = 'a zone-redundant vault with no item passes'; Vault = 'rsv-zrs'; Points = 'none-item'; Finding = $false }
        @{ Label = 'a Backup vault with Cross Region Restore on passes'; Vault = 'bvault-geo-crr-on'; Points = 'none-item'; Finding = $false }
        @{ Label = 'a locally redundant Backup vault gives the finding'; Vault = 'bvault-lrs'; Points = 'none-item'; Finding = $true; Detail = 'LocallyRedundant, Cross Region Restore Disabled' }
    )

    # Findings that have several conditions (the cross-subscription finding of an item has up to three, the zonal one up to three): the parts of the detail in order of
    # importance, kept whole, at most 80 characters (New-PostureFinding cuts a longer detail in the middle of a word). The vault holds three items in another
    # subscription: a vault-tier point that needs the setting, snapshot-tier points only, and an encrypted VM. A part that does not fit is left out whole and counted.
    $script:DetailCase = @(
        @{ Label = 'cross-subscription with the setting Disabled and three conditions: all three fit'; Vault = 'rsv-geo-csr-off'; Intents = @(); Check = 'cross-subscription'; Detail = 'Disabled; 1 of 3 need it; 1 of 3 snapshot-only; 1 of 3 encrypted (ADE)' }
        @{ Label = 'cross-subscription with the setting PermanentlyDisabled and three conditions: the first stays whole and the others are counted'; Vault = 'rsv-geo-csr-permanent'; Intents = @(); Check = 'cross-subscription'; Detail = 'permanently disabled (irreversible); 1 of 3 need it; +2 more' }
        @{ Label = 'zonal with a vault that fails and two conditions of the items: the vault and the first condition stay and the rest is counted'; Vault = 'rsv-lone'; Intents = @('zonal'); Check = 'zonal'; Detail = 'GeoRedundant, Cross Region Restore Disabled; 1 of 3 snapshot-only; +1 more' }
        @{ Label = 'zonal with a locally redundant vault: the same, with a longer first part'; Vault = 'rsv-lrs'; Intents = @('zonal'); Check = 'zonal'; Detail = 'LocallyRedundant, Cross Region Restore Disabled; 1 of 3 snapshot-only; +1 more' }
    )

    # An item that Learn excludes from Cross Subscription Restore (an ADE-encrypted VM, a point of a VM on unmanaged disks) is a finding whatever the setting of the vault says, because
    # enabling the setting cannot help it: the setting is not read for it, so an Unknown one does not fail the unit. Each row is one exclusion with the setting written as a word of the fact
    # (Foo is no word, <missing> is a vault that does not carry the fact).
    $script:ExcludedItemCase = @(
        foreach ($exclusion in @(
                @{ Name = 'an ADE-encrypted VM'; List = 'encrypted-vault'; Text = '1 of 1 encrypted (ADE)' }
                @{ Name = 'a point on unmanaged disks'; List = 'unmanaged-vault'; Text = '1 of 1 on unmanaged disks' })) {
            foreach ($written in @('Enabled', 'Disabled', 'PermanentlyDisabled', 'Foo', '<missing>')) {
                @{ Label = "$($exclusion.Name) with the setting written '$written' is the same finding, and the unit is inspected"; Points = $exclusion.List; StateWord = $written; Detail = $exclusion.Text }
            }
        }
    )

    # The service words of the cross-region outcome (Get-CrossRegionOutcome) and of the zonal outcome (Get-ZonalVaultOutcome) are compared case-sensitively, the way the
    # group compares every service word: a word in another spelling is not that word, so the outcome is Unknown and never a verdict. The words are the ones that the API
    # writes: Enabled and Disabled for Cross Region Restore; GeoRedundant, LocallyRedundant and ZoneRedundant for the storage redundancy. Each row is a pair of vault facts
    # and the outcome that the module shows: Unknown is unavailable(engine-error) with the one unit failed, Pass is a complete run with no finding, Fail is a complete run
    # with the finding. A wrong spelling is written in lower case and in upper case, and it is paired with every word of the other fact whose outcome it decides, so that
    # each comparison of the two functions has rows in which only that comparison decides: a mutant that makes one of them case-insensitive turns Unknown into a verdict.
    # The control rows write the words as documented and show the verdicts that the code gives, so that the table proves that the words are the real ones.
    $script:CrossRegionWordCase = @(
        # Cross Region Restore in a wrong spelling: no branch fires (Disabled and Enabled are not matched), whatever the redundancy is.
        foreach ($written in @('enabled', 'ENABLED', 'disabled', 'DISABLED')) {
            foreach ($partner in @('GeoRedundant', 'LocallyRedundant', 'ZoneRedundant')) {
                @{ Label = "Cross Region Restore written '$written' is not a service word, with $partner : Unknown"; RestoreWord = $written; RedundancyWord = $partner; Expect = 'Unknown' }
            }
        }
        # Cross Region Restore Enabled with the redundancy in a wrong spelling: the redundancy words of the Pass and the Fail branches are not matched.
        foreach ($written in @('georedundant', 'GEOREDUNDANT', 'locallyredundant', 'LOCALLYREDUNDANT', 'zoneredundant', 'ZONEREDUNDANT')) {
            @{ Label = "redundancy written '$written' is not a service word, with Cross Region Restore Enabled : Unknown"; RestoreWord = 'Enabled'; RedundancyWord = $written; Expect = 'Unknown' }
        }
        @{ Label = 'the documented words Disabled and GeoRedundant give Fail (Cross Region Restore is off)'; RestoreWord = 'Disabled'; RedundancyWord = 'GeoRedundant'; Expect = 'Fail' }
        @{ Label = 'the documented words Enabled and GeoRedundant give Pass'; RestoreWord = 'Enabled'; RedundancyWord = 'GeoRedundant'; Expect = 'Pass' }
        @{ Label = 'the documented words Enabled and LocallyRedundant give Fail (not a geo-redundant vault)'; RestoreWord = 'Enabled'; RedundancyWord = 'LocallyRedundant'; Expect = 'Fail' }
        @{ Label = 'the documented words Enabled and ZoneRedundant give Fail (not a geo-redundant vault)'; RestoreWord = 'Enabled'; RedundancyWord = 'ZoneRedundant'; Expect = 'Fail' }
    )
    $script:ZonalWordCase = @(
        # Cross Region Restore in a wrong spelling, with a redundancy that does not decide alone (ZoneRedundant is a Pass whatever Cross Region Restore says).
        foreach ($written in @('enabled', 'ENABLED', 'disabled', 'DISABLED')) {
            foreach ($partner in @('GeoRedundant', 'LocallyRedundant')) {
                @{ Label = "Cross Region Restore written '$written' is not a service word, with $partner : Unknown"; RestoreWord = $written; RedundancyWord = $partner; Expect = 'Unknown' }
            }
        }
        # Cross Region Restore Disabled (so that it does not decide a Pass) with the redundancy in a wrong spelling.
        foreach ($written in @('georedundant', 'GEOREDUNDANT', 'locallyredundant', 'LOCALLYREDUNDANT', 'zoneredundant', 'ZONEREDUNDANT')) {
            @{ Label = "redundancy written '$written' is not a service word, with Cross Region Restore Disabled : Unknown"; RestoreWord = 'Disabled'; RedundancyWord = $written; Expect = 'Unknown' }
        }
        @{ Label = 'the documented words Disabled and ZoneRedundant give Pass (a zone-redundant vault)'; RestoreWord = 'Disabled'; RedundancyWord = 'ZoneRedundant'; Expect = 'Pass' }
        @{ Label = 'the documented words Enabled and GeoRedundant give Pass (Cross Region Restore is on)'; RestoreWord = 'Enabled'; RedundancyWord = 'GeoRedundant'; Expect = 'Pass' }
        @{ Label = 'the documented words Disabled and GeoRedundant give Fail'; RestoreWord = 'Disabled'; RedundancyWord = 'GeoRedundant'; Expect = 'Fail' }
        @{ Label = 'the documented words Disabled and LocallyRedundant give Fail'; RestoreWord = 'Disabled'; RedundancyWord = 'LocallyRedundant'; Expect = 'Fail' }
    )

    # The Cross Subscription Restore state of a vault is read once, into one of the four words of the fact (Enabled, Disabled, PermanentlyDisabled, Unknown), with an ordinal
    # compare: a text that is not one of the three documented spellings (another letter case, a word that is not a state, an empty text, a state that is missing) is Unknown, and
    # Unknown is a failed unit: it never gives a verdict, and it is never ready. Each row is one state and the outcome that the module shows: Ready is a complete run with no
    # finding, Disabled and PermanentlyDisabled are a complete run with the finding (the second one irreversible), Unknown is unavailable(engine-error) with the one unit failed
    # and no finding. The same rows run in the two paths that read the state: an item with a vault-tier point in another subscription, and the intent of Options.intents with no item.
    $script:SubscriptionStateCase = @(
        @{ Label = 'the documented word Enabled is ready'; StateWord = 'Enabled'; Expect = 'Ready' }
        @{ Label = 'the documented word Disabled gives the finding'; StateWord = 'Disabled'; Expect = 'Disabled' }
        @{ Label = 'the documented word PermanentlyDisabled gives the finding, irreversible'; StateWord = 'PermanentlyDisabled'; Expect = 'PermanentlyDisabled' }
        @{ Label = 'the word Unknown that the fact writes for a state it could not read is Unknown: a failed unit'; StateWord = 'Unknown'; Expect = 'Unknown' }
        foreach ($written in @('enabled', 'ENABLED', 'disabled', 'DISABLED', 'permanentlydisabled', 'PERMANENTLYDISABLED', 'Foo')) {
            @{ Label = "the state written '$written' is not a documented spelling: Unknown, a failed unit"; StateWord = $written; Expect = 'Unknown' }
        }
        @{ Label = 'an empty state is Unknown: a failed unit'; StateWord = ''; Expect = 'Unknown' }
        @{ Label = 'a state that the fact does not carry is Unknown: a failed unit'; StateWord = '<missing>'; Expect = 'Unknown' }
    )

    # The recovery point words (Get-RecoveryPointFact): the status Valid and the tier types HardenedRP and ArchivedRP (the vault tier) and InstantRP (the snapshot tier) are
    # compared case-sensitively. A word in another spelling is not that word, so a point whose one tier detail has it states no tier: the tier is Unknown and the item is a failed
    # unit, never a vault-tier point (which would be ready) and never a snapshot-tier one (which would be a finding). Each row is the one tier detail of the one recovery point of an
    # item and the outcome that the module shows. A wrong spelling is written in lower case and in upper case; the control rows write the words as documented.
    $script:RecoveryPointWordCase = @(
        @{ Label = 'the documented words Valid and HardenedRP are a vault-tier point: ready'; StatusWord = 'Valid'; TypeWord = 'HardenedRP'; Expect = 'Vault' }
        @{ Label = 'the documented words Valid and ArchivedRP are a vault-tier point: ready'; StatusWord = 'Valid'; TypeWord = 'ArchivedRP'; Expect = 'Vault' }
        @{ Label = 'the documented words Valid and InstantRP are a snapshot-tier point: the findings'; StatusWord = 'Valid'; TypeWord = 'InstantRP'; Expect = 'Snapshot' }
        foreach ($written in @('valid', 'VALID')) {
            @{ Label = "the status written '$written' is not the word Valid: the tier is Unknown, a failed unit"; StatusWord = $written; TypeWord = 'HardenedRP'; Expect = 'Unknown' }
        }
        foreach ($word in @('HardenedRP', 'ArchivedRP', 'InstantRP')) {
            foreach ($written in @($word.ToLowerInvariant(), $word.ToUpperInvariant())) {
                @{ Label = "the type written '$written' is not the word $word : the tier is Unknown, a failed unit"; StatusWord = 'Valid'; TypeWord = $written; Expect = 'Unknown' }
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

    # The artifact is closed: the schema lists the words of each fact (redundancy GeoRedundant, LocallyRedundant, ZoneRedundant or Unknown; crossRegionRestore Enabled, Disabled or Unknown;
    # crossSubscriptionRestore Enabled, Disabled, PermanentlyDisabled or Unknown). The module writes a documented word as it is and every other word as Unknown, whatever the source of the
    # facts says: another letter case, a text that is no word, an empty text and a fact that is missing.
    $script:ArtifactWordCase = @(
        foreach ($fact in @(
                @{ Fact = 'redundancy'; Word = @('GeoRedundant', 'LocallyRedundant', 'ZoneRedundant') }
                @{ Fact = 'crossRegionRestore'; Word = @('Enabled', 'Disabled') }
                @{ Fact = 'crossSubscriptionRestore'; Word = @('Enabled', 'Disabled', 'PermanentlyDisabled') })) {
            foreach ($word in @($fact.Word)) { @{ Label = "$($fact.Fact) written '$word' (the documented word) stays $word"; Fact = $fact.Fact; Word = $word; Expected = $word } }
            @{ Label = "$($fact.Fact) written 'Unknown' stays Unknown"; Fact = $fact.Fact; Word = 'Unknown'; Expected = 'Unknown' }
            foreach ($word in @($fact.Word)) {
                foreach ($written in @($word.ToLowerInvariant(), $word.ToUpperInvariant())) { @{ Label = "$($fact.Fact) written '$written' is not the word $word : Unknown"; Fact = $fact.Fact; Word = $written; Expected = 'Unknown' } }
            }
            @{ Label = "$($fact.Fact) written 'Foo' is no word: Unknown"; Fact = $fact.Fact; Word = 'Foo'; Expected = 'Unknown' }
            @{ Label = "$($fact.Fact) written as an empty text is Unknown"; Fact = $fact.Fact; Word = ''; Expected = 'Unknown' }
            @{ Label = "$($fact.Fact) that the vault does not carry is Unknown"; Fact = $fact.Fact; Word = '<missing>'; Expected = 'Unknown' }
        }
    )

    # The results that the artifact is written for, against the real schema: complete (a vault with an item and a finding), partial (a vault that is read and one whose redundancy
    # the service does not state), unavailable (no vault) and not-applicable (a provider that is not azure-backup).
    $script:RealArtifactCase = @(
        @{ Label = 'a complete result'; Kind = 'complete' }
        @{ Label = 'a partial result'; Kind = 'partial' }
        @{ Label = 'an unavailable result'; Kind = 'unavailable' }
        @{ Label = 'a not-applicable result'; Kind = 'not-applicable' }
    )

    # The type of a vault is one of two words, the type of a Recovery Services vault and the type of a Backup vault, and it is compared ordinally like every service word: another
    # letter case, a text that is no type, an empty text and a type that is missing make the vault Unknown, so its units are failed (engine-error) and no finding is made from its facts,
    # and the artifact leaves the vault out (its schema lists the two types). A vault of a documented type is judged as before.
    $script:VaultTypeCase = @(
        @{ Label = 'a Recovery Services vault, written as documented, is judged'; VaultName = 'rsv-geo-crr-on'; TypeWord = 'Microsoft.RecoveryServices/vaults'; Judged = $true }
        @{ Label = 'a Backup vault, written as documented, is judged'; VaultName = 'bvault-geo-crr-on'; TypeWord = 'Microsoft.DataProtection/backupVaults'; Judged = $true }
        foreach ($written in @('microsoft.recoveryservices/vaults', 'MICROSOFT.RECOVERYSERVICES/VAULTS', 'microsoft.dataprotection/backupvaults', 'MICROSOFT.DATAPROTECTION/BACKUPVAULTS')) {
            @{ Label = "a vault of the type written '$written' is not a documented type: Unknown, a failed unit"; VaultName = 'rsv-geo-crr-on'; TypeWord = $written; Judged = $false }
        }
        @{ Label = 'a vault of the type Foo is Unknown, a failed unit'; VaultName = 'rsv-geo-crr-on'; TypeWord = 'Foo'; Judged = $false }
        @{ Label = 'a vault of an empty type is Unknown, a failed unit'; VaultName = 'rsv-geo-crr-on'; TypeWord = ''; Judged = $false }
        @{ Label = 'a vault that carries no type is Unknown, a failed unit'; VaultName = 'rsv-geo-crr-on'; TypeWord = '<missing>'; Judged = $false }
    )

    $script:CrossRegionCase = & $script:FillRow $script:CrossRegionCase @{ Detail = ''; Reason = ''; Location = '' }
    $script:ItemCase = & $script:FillRow $script:ItemCase @{ Detail = ''; TierDetail = '' }
    $script:ZonalCase = & $script:FillRow $script:ZonalCase @{ Detail = '' }
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'restore-readiness.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'restore-readiness.json'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'restore-readiness'
    $script:ModuleId = 'restore-readiness'

    # What one Pester process may hold from the other files: the repository modules that are loaded before this file loads anything stay, and only the ones
    # that this file adds go in AfterAll (the way tests/unit/stage-framework/StageModuleContract.Tests.ps1 does it).
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:FixtureRoot 'PostureTestSupport.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'protection-posture' '_common.ps1')
    Import-Module (Join-Path $script:LibRoot 'ScanJson.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanQuery.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:LibRoot 'StageOrchestrator.psm1')

    $script:Sub = Get-PostureTestSubscription
    $script:VaultRow = @{}
    foreach ($row in @((Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'vaults.json') -Raw | ConvertFrom-Json).vaults)) { $script:VaultRow[[string]$row.name] = $row }
    $script:PointList = (Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'recovery-points.json') -Raw | ConvertFrom-Json).lists
    $script:ItemRowText = (Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'item-row.json') -Raw)
    $script:Baseline = Get-PostureTestBaseline
    $script:ArtifactSchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'posture-module-artifact.schema.json'))

    # The four shared functions: the stubs where no real function is loaded; Mock replaces them in each test.
    $script:Stubs = Install-PostureStubs

    # The world of one test: the vaults that Get-VaultFacts returns and what the fake az answers. It is one hashtable, and the mocks and the handler below close over
    # it: code that runs inside the module (a mock body, the fake az) cannot read a $script: variable of this file, because the script scope of a script that is
    # called with & is the script scope that such code finds first.
    $script:World = @{
        Vaults            = [System.Collections.Generic.List[object]]::new()
        FactsCoverage     = [pscustomobject]@{ state = 'complete' }
        ArgReply          = @{}
        PointReply        = @{}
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
                $match = [regex]::Match($call.Url, '\Ahttps://management\.azure\.com(?<item>/subscriptions/[^?]+)/recoveryPoints\?api-version=2026-10-01\z')
                if ($match.Success -and $world.PointReply.ContainsKey($match.Groups['item'].Value)) { return $world.PointReply[$match.Groups['item'].Value] }
            }
            $null
        }.GetNewClosure())
    $script:HandlerMain = $script:Az.Handler
    $script:AzSaved = Install-PostureFakeAz -State $script:Az

    function Get-TestVault {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Name, [string]$Location, [string[]]$ReadError = @(), [string]$SubscriptionName)
        $arguments = @{ Row = $script:VaultRow[$Name]; ReadError = $ReadError }
        if ($PSBoundParameters.ContainsKey('Location')) { $arguments['Location'] = $Location }
        if ($PSBoundParameters.ContainsKey('SubscriptionName')) { $arguments['SubscriptionName'] = $SubscriptionName }
        ConvertTo-PostureTestVault @arguments
    }

    # The reply for a recovery point list: a name of recovery-points.json, or one of the failures.
    function Get-PointReply {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Points)
        switch -CaseSensitive ($Points) {
            'forbidden' { return (New-PostureFailReply -Phrase 'Forbidden' -Code 'AuthorizationFailed') }
            'server-error' { return (New-PostureFailReply -Phrase 'Internal Server Error' -Code 'InternalServerError') }
            'not-json' { return @{ ExitCode = 0; Output = @('this is not json') } }
            default { return (New-PostureRestReply -Body $script:PointList.$Points) }
        }
    }

    # One item: a Resource Graph row and the reply for its recovery points. Source names the subscription of the VM that it protects ('none': the row has no source).
    function New-TestItem {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][string]$Name, [string]$Source = 'workload', [string]$Points = 'vault-and-snapshot')
        $itemId = New-PostureTestResourceId -Kind item -Name $Name -Subscription $Vault.subscriptionId -VaultName $Vault.name
        $vmId = if ($Source -ceq 'none') { '' } else { New-PostureTestResourceId -Kind vm -Name $Name -Subscription $script:Sub[$Source] -ResourceGroup 'rg-source-example' }
        $text = $script:ItemRowText.Replace('{itemId}', $itemId).Replace('{vmName}', $Name).Replace('{sourceResourceId}', $vmId)
        $row = (ConvertFrom-Json -InputObject $text).row
        if ($Source -ceq 'none') { $row.properties.PSObject.Properties.Remove('sourceResourceId'); $row.properties.PSObject.Properties.Remove('virtualMachineId') }
        [pscustomobject]@{ Id = $itemId; Row = $row; Points = $Points }
    }

    # Puts a vault, and the items that it holds, into the world of the test.
    function Register-TestVault {
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Vault, [object[]]$Item = @(), [switch]$Truncated, [hashtable]$GraphReply)
        $script:World.Vaults.Add($Vault)
        $rows = @($Item | ForEach-Object { $_.Row })
        $script:World.ArgReply[$Vault.id] = if ($PSBoundParameters.ContainsKey('GraphReply')) { $GraphReply } else { New-PostureGraphReply -Row $rows -Truncated:$Truncated }
        foreach ($entry in $Item) { $script:World.PointReply[$entry.Id] = Get-PointReply -Points $entry.Points }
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
            [string]$Region = 'westus',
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
            RunId          = 'rr-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
            SubscriptionId = $subscription
            Region         = $Region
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
        if ($PSBoundParameters.ContainsKey('Check')) { return @($all | Where-Object { [string]::Equals($_.id, "restore-readiness.$Check", [System.StringComparison]::Ordinal) }) }
        $all
    }

    function Assert-Result {
        [CmdletBinding()]
        param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][string]$State, [string]$Reason, [hashtable]$Scope)
        $check = Test-StageModuleResult -Result $Result
        $check.Valid | Should -BeTrue -Because ('the result is valid under the stage-result contract: ' + (@($check.Errors) -join '; '))
        $Result.schemaVersion | Should -BeExactly '2.0'
        $Result.stage | Should -BeExactly 'protect'
        $Result.module.id | Should -BeExactly 'restore-readiness'
        $Result.coverage.state | Should -BeExactly $State
        if ($PSBoundParameters.ContainsKey('Reason') -and $Reason) {
            $Result.coverage.reason | Should -BeExactly $Reason
            [void]$script:ReasonsSeen.Add($Reason)
        }
        elseif ($State -ceq 'complete') { $Result.coverage.PSObject.Properties.Name | Should -Not -Contain 'reason' }
        if ($PSBoundParameters.ContainsKey('Scope')) {
            $Result.coverage.PSObject.Properties.Name | Should -Contain 'scope'
            $Result.coverage.scope.unit | Should -BeExactly 'items'
            foreach ($key in $Scope.Keys) { $Result.coverage.scope.$key | Should -Be $Scope[$key] -Because "coverage.scope.$key" }
        }
    }

    function Get-GraphCall { @($script:Az.Calls | Where-Object { [string]::Equals($_.Method, 'POST', [System.StringComparison]::Ordinal) }) }
    function Get-PointCall { @($script:Az.Calls | Where-Object { [string]::Equals($_.Method, 'GET', [System.StringComparison]::Ordinal) }) }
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

Describe 'restore-readiness' {

    BeforeEach {
        $script:World.Vaults.Clear()
        $script:World.FactsCoverage = [pscustomobject]@{ state = 'complete' }
        $script:World.ArgReply.Clear()
        $script:World.PointReply.Clear()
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
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'complete'
            $result.module.class | Should -BeExactly 'protection-posture'
            $result.module.maturity | Should -BeExactly 'ga'
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            @($result.measurements).Count | Should -Be 0
        }

        It 'reads the vault facts once, through Get-VaultFacts with the context and no options of its own, and the baseline once' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
            $context = New-TestContext
            $null = Invoke-Module -Context $context -Options @{}
            Should -Invoke Get-VaultFacts -Times 1 -Exactly -ParameterFilter { $Context.Stage -ceq 'protect' -and $Options -is [hashtable] -and $Options.Count -eq 0 }
            Should -Invoke Read-PostureBaseline -Times 1 -Exactly
        }
    }

    Context 'the provider gate' {
        It 'a manifest whose backup provider is <Label> gives applies=<Applies>' -ForEach $script:ProviderCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $context = New-TestContext -Region 'eastus' -Manifest (New-ProviderManifest -Source @{ backupProvider = $Provider })
            $result = Invoke-Module -Context $context -Options @{}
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
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus' -Manifest (New-ProviderManifest -Source @{ backupPartner = 'litware-backup' })) -Options @{}
            Assert-Result -Result $result -State 'not-applicable' -Reason 'provider-not-azure-backup'
        }

        It 'a manifest with no source section, an empty manifest and no manifest at all run the module' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            foreach ($manifest in @([pscustomobject]@{ spec = [pscustomobject]@{} }, [pscustomobject]@{})) {
                $result = Invoke-Module -Context (New-TestContext -Region 'eastus' -Manifest $manifest) -Options @{}
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
        }

        It 'a manifest that is a hashtable with the provider azure-backup runs the module' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $context = New-TestContext -Region 'eastus' -Manifest ([pscustomobject]@{ spec = @{ source = @{ backupProvider = 'azure-backup' } } })
            $result = Invoke-Module -Context $context -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
        }
    }

    Context 'the options' {
        It 'refuses <Label> with unavailable(customer-config) before it reads anything' -ForEach $script:BadOptionCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options $Options
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
            @($result.findings).Count | Should -Be 0
            Should -Invoke Get-VaultFacts -Times 0 -Exactly
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'accepts <Label>' -ForEach $script:GoodOptionCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options $Options
            $result.coverage.state | Should -BeIn @('complete', 'partial')
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            Should -Invoke Get-VaultFacts -Times 1 -Exactly
        }
    }

    Context 'the cross-region check and the scope of the intents' {
        It '<Label>' -ForEach $script:CrossRegionCase {
            $testVault = if ($Location) { Get-TestVault -Name $Vault -Location $Location } else { Get-TestVault -Name $Vault }
            Register-TestVault -Vault $testVault
            $options = @{ useTwinContext = $UseTwin }
            if (@($Intents).Count -gt 0) { $options['intents'] = $Intents }
            $result = Invoke-Module -Context (New-TestContext -Region $TwinRegion) -Options $options
            if ($Reason) { Assert-Result -Result $result -State $State -Reason $Reason -Scope @{ total = $Total; inspected = $Inspected } }
            else { Assert-Result -Result $result -State $State -Scope @{ total = $Total; inspected = $Inspected } }
            $found = @(Get-Finding -Result $result -Check 'cross-region')
            if ($Finding) {
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly 'high'
                $found[0].category | Should -BeExactly 'recovery'
                $found[0].resourceRef | Should -BeExactly $testVault.id
                $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.cross-region' -Detail $Detail)
            }
            else { $found.Count | Should -Be 0 }
            @(Get-Finding -Result $result).Count | Should -Be $found.Count -Because 'no check but cross-region has an intent here'
        }

        It 'a twin Region that differs gives a cross-region intent with useTwinContext true and none with false' {
            $vault = Get-TestVault -Name 'rsv-lone'
            Register-TestVault -Vault $vault
            $withTwin = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ useTwinContext = $true }
            @(Get-Finding -Result $withTwin -Check 'cross-region').Count | Should -Be 1
            $script:Az.Calls.Clear()
            $without = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ useTwinContext = $false }
            @(Get-Finding -Result $without -Check 'cross-region').Count | Should -Be 0
            Assert-Result -Result $without -State 'complete' -Scope @{ total = 0; inspected = 0; skipped = 0; timedOut = 0; failed = 0 }
        }

        It 'with useTwinContext false and a zonal intent in the options, the Region of the twin is not read: a Region that differs adds no cross-region intent' {
            $testVault = Get-TestVault -Name 'rsv-lone'
            Register-TestVault -Vault $testVault
            $withTwin = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ useTwinContext = $true; intents = @('zonal') }
            (@(Get-Finding -Result $withTwin | ForEach-Object { $_.id } | Sort-Object) -join ',') | Should -BeExactly 'restore-readiness.cross-region,restore-readiness.zonal'
            $without = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ useTwinContext = $false; intents = @('zonal') }
            (@(Get-Finding -Result $without | ForEach-Object { $_.id } | Sort-Object) -join ',') | Should -BeExactly 'restore-readiness.zonal'
        }

        It 'with useTwinContext false and no intent in the options it makes no Azure call at all (nothing can be an intent)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone') -Item @(New-TestItem -Vault (Get-TestVault -Name 'rsv-lone') -Name 'vm-example-1')
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus' -SubscriptionName 'twin') -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
            $script:Az.Calls.Count | Should -Be 0
        }

        It 'compares regions with no rule of the culture of the machine: the location ITALYNORTH is the region italynorth under tr-TR as under any other culture' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone' -Location 'ITALYNORTH')
            $before = [System.Threading.Thread]::CurrentThread.CurrentCulture
            try {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
                $result = Invoke-Module -Context (New-TestContext -Region 'italynorth') -Options @{}
            }
            finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $before }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
            @($result.findings).Count | Should -Be 0
        }

        It 'the observed vault (geo-redundant, Cross Region Restore Disabled, Cross Subscription Restore Enabled) gives the cross-region finding for a twin in another region' {
            $live = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'vault-api' 'vaults.json') -Raw | ConvertFrom-Json).data[0]
            $row = [pscustomobject]@{
                name = 'rsv-lone'; type = 'Microsoft.RecoveryServices/vaults'; location = [string]$live.location; subscription = 'vault'
                facts = [pscustomobject]@{
                    redundancy               = [string]$live.properties.redundancySettings.standardTierStorageRedundancy
                    crossRegionRestore       = [string]$live.properties.redundancySettings.crossRegionRestore
                    crossSubscriptionRestore = [string]$live.properties.restoreSettings.crossSubscriptionRestoreSettings.crossSubscriptionRestoreState
                }
            }
            $row.facts.redundancy | Should -BeExactly 'GeoRedundant'
            $row.facts.crossRegionRestore | Should -BeExactly 'Disabled'
            $row.facts.crossSubscriptionRestore | Should -BeExactly 'Enabled'
            $vault = ConvertTo-PostureTestVault -Row $row
            Register-TestVault -Vault $vault
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            $found = @(Get-Finding -Result $result -Check 'cross-region')
            $found.Count | Should -Be 1
            $found[0].severity | Should -BeExactly 'high'
            $result.coverage.state | Should -BeExactly 'complete'
        }
    }

    Context 'the cross-subscription and vault-tier checks over one protected item' {
        It '<Label>' -ForEach $script:ItemCase {
            $testVault = Get-TestVault -Name $Vault
            Register-TestVault -Vault $testVault -Item @(New-TestItem -Vault $testVault -Name 'vm-example-1' -Source $Source -Points $Points)
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName $Twin) -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = $Total; inspected = $Inspected; skipped = 0; timedOut = 0; failed = 0 }
            $crossFinding = @(Get-Finding -Result $result -Check 'cross-subscription')
            $tierFinding = @(Get-Finding -Result $result -Check 'vault-tier')
            if ($Cross) {
                $crossFinding.Count | Should -Be 1
                $crossFinding[0].severity | Should -BeExactly 'high'
                $crossFinding[0].resourceRef | Should -BeExactly $testVault.id
                $crossFinding[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.cross-subscription' -Detail $Detail)
            }
            else { $crossFinding.Count | Should -Be 0 }
            if ($Tier) {
                $tierFinding.Count | Should -Be 1
                $tierFinding[0].severity | Should -BeExactly 'high'
                $tierFinding[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.vault-tier' -Detail $TierDetail)
            }
            else { $tierFinding.Count | Should -Be 0 }
            @(Get-Finding -Result $result).Count | Should -Be ($crossFinding.Count + $tierFinding.Count) -Because 'only the two checks of an item have an intent here'
        }

        It 'a cross-subscription intent in Options.intents with useTwinContext false takes the strictest target: it needs a vault-tier point and the setting Enabled' {
            $ok = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $ok -Item @(New-TestItem -Vault $ok -Name 'vm-example-1' -Source 'workload' -Points 'vault-only')
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; intents = @('cross-subscription') }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            @(Get-Finding -Result $result).Count | Should -Be 0

            $script:World.Vaults.Clear(); $script:World.ArgReply.Clear(); $script:World.PointReply.Clear()
            $off = Get-TestVault -Name 'rsv-geo-csr-off'
            Register-TestVault -Vault $off -Item @(New-TestItem -Vault $off -Name 'vm-example-2' -Source 'workload' -Points 'vault-only')
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; intents = @('cross-subscription') }
            @(Get-Finding -Result $result -Check 'cross-subscription').Count | Should -Be 1
        }

        It 'a cross-subscription intent in Options.intents holds even when the twin is in the subscription of the VM (the option states the intent)' {
            $off = Get-TestVault -Name 'rsv-geo-csr-off'
            Register-TestVault -Vault $off -Item @(New-TestItem -Vault $off -Name 'vm-example-1' -Source 'twin' -Points 'vault-only')
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'twin') -Options @{ intents = @('cross-subscription') }
            @(Get-Finding -Result $result -Check 'cross-subscription').Count | Should -Be 1
        }

        It 'with useTwinContext false the subscription of the twin is not read: another subscription gives no intent' {
            $off = Get-TestVault -Name 'rsv-geo-csr-off'
            Register-TestVault -Vault $off -Item @(New-TestItem -Vault $off -Name 'vm-example-1' -Source 'workload' -Points 'snapshot-only')
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'twin') -Options @{ useTwinContext = $false }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
            @(Get-Finding -Result $result).Count | Should -Be 0
            @(Get-PointCall).Count | Should -Be 0 -Because 'no intent, so no recovery point is read'
        }

        It 'with useTwinContext true and a twin in another subscription, a region intent and a subscription intent give one finding for each check' {
            $vault = Get-TestVault -Name 'rsv-lone'
            $script:World.Vaults.Clear()
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points 'snapshot-only')
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus' -SubscriptionName 'twin') -Options @{}
            (@(Get-Finding -Result $result | ForEach-Object { $_.id } | Sort-Object)) -join ',' | Should -BeExactly 'restore-readiness.cross-region,restore-readiness.cross-subscription,restore-readiness.vault-tier'
        }

        It 'aggregates the items of a vault into one finding for each check, with the counts and no name of an item' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            $items = @(
                (New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points 'vault-and-snapshot')
                (New-TestItem -Vault $vault -Name 'vm-example-2' -Source 'workload' -Points 'snapshot-only')
                (New-TestItem -Vault $vault -Name 'vm-example-3' -Source 'workload' -Points 'encrypted-vault')
            )
            Register-TestVault -Vault $vault -Item $items
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 3; inspected = 3 }
            $cross = @(Get-Finding -Result $result -Check 'cross-subscription')
            $cross.Count | Should -Be 1
            $cross[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.cross-subscription' -Detail '1 of 3 snapshot-only; 1 of 3 encrypted (ADE)')
            @(Get-Finding -Result $result -Check 'vault-tier').Count | Should -Be 1
            (Get-Finding -Result $result -Check 'vault-tier')[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.vault-tier' -Detail '1 of 3 item(s) have no vault-tier recovery point')
        }

        It 'a point on unmanaged disks gives no cross-subscription finding for an item that has no subscription intent, even when a region intent makes the item a unit' {
            $testVault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $testVault -Item @(New-TestItem -Vault $testVault -Name 'vm-example-1' -Source 'twin' -Points 'unmanaged-vault')
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus' -SubscriptionName 'twin') -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
            @(Get-Finding -Result $result).Count | Should -Be 0 -Because 'the vault passes the region check and the VM is in the subscription of the twin, so only the vault-tier check is left and it passes'
            @(Get-PointCall).Count | Should -Be 1 -Because 'the item was read, so the empty answer is not an item that was never looked at'
        }

        It 'an item whose source subscription cannot be read is a failed unit when the intent depends on it (no guess)' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'none' -Points 'vault-only')
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
            @(Get-Finding -Result $result).Count | Should -Be 0
        }

        It 'a row that belongs to another vault is not an item of this one, even when the name of that vault starts with the name of this one' {
            $testVault = Get-TestVault -Name 'rsv-geo-crr-on'
            $other = Get-TestVault -Name 'rsv-geo-crr-on-redundancy-unknown'
            $foreign = New-TestItem -Vault $other -Name 'vm-example-1' -Source 'workload' -Points 'vault-only'
            Register-TestVault -Vault $testVault -GraphReply (New-PostureGraphReply -Row @($foreign.Row))
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
            @($result.findings).Count | Should -Be 0
        }

        It 'compares the subscription of the VM with the subscription of the twin without letter case: an item of the twin subscription, written in capital letters, gives no intent' {
            $testVault = Get-TestVault -Name 'rsv-geo-csr-off'
            $entry = New-TestItem -Vault $testVault -Name 'vm-example-1' -Source 'twin' -Points 'snapshot-only'
            $entry.Row.properties.sourceResourceId = $entry.Row.properties.sourceResourceId.ToUpperInvariant()
            $entry.Row.properties.virtualMachineId = $entry.Row.properties.virtualMachineId.ToUpperInvariant()
            Register-TestVault -Vault $testVault -Item @($entry)
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'twin') -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
            @($result.findings).Count | Should -Be 0
        }

        It 'compares the subscription of the vault with the target of the restore without letter case: a vault that states its subscription in capital letters is in the twin subscription' {
            $testVault = Get-TestVault -Name 'rsv-geo-csr-off'
            $entry = New-TestItem -Vault $testVault -Name 'vm-example-1' -Source 'workload' -Points 'vault-only'
            $testVault.subscriptionId = $testVault.subscriptionId.ToUpperInvariant()
            Register-TestVault -Vault $testVault -Item @($entry)
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'vault') -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            @(Get-Finding -Result $result -Check 'cross-subscription').Count | Should -Be 0
        }
    }

    Context 'an item that Learn excludes is a finding whatever the setting of Cross Subscription Restore says' {
        It '<Label>' -ForEach $script:ExcludedItemCase {
            $testVault = Get-TestVault -Name 'rsv-geo-crr-on'
            if ($StateWord -ceq '<missing>') { $testVault.facts.PSObject.Properties.Remove('crossSubscriptionRestore') }
            else { $testVault.facts.crossSubscriptionRestore = $StateWord }
            Register-TestVault -Vault $testVault -Item @(New-TestItem -Vault $testVault -Name 'vm-example-1' -Source 'workload' -Points $Points)
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'twin') -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
            $found = @(Get-Finding -Result $result -Check 'cross-subscription')
            $found.Count | Should -Be 1
            $found[0].severity | Should -BeExactly 'high'
            $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.cross-subscription' -Detail $Detail)
            @(Get-Finding -Result $result).Count | Should -Be 1
        }
    }

    Context 'an item whose recovery points cannot be read is never a pass' {
        It 'gives <State>(<Reason>) for <Label>' -ForEach $script:UnreadableItemCase {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points $Points)
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State $State -Reason $Reason -Scope @{ total = 1; inspected = 0; failed = 1; skipped = 0; timedOut = 0 }
            @(Get-Finding -Result $result -Check 'vault-tier').Count | Should -Be 0 -Because 'a check that was not evaluated gives no finding and no pass'
        }

        It 'with two items, one read and one denied, is partial(rbac) and keeps the finding of the item that was read' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(
                (New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points 'snapshot-only')
                (New-TestItem -Vault $vault -Name 'vm-example-2' -Source 'workload' -Points 'forbidden')
            )
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'partial' -Reason 'rbac' -Scope @{ total = 2; inspected = 1; failed = 1 }
            @(Get-Finding -Result $result -Check 'vault-tier').Count | Should -Be 1
            $result.coverage.fraction | Should -Be 0.5
        }

        It 'a denied read outranks a server error as the reason, and both are counted as failed' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(
                (New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points 'server-error')
                (New-TestItem -Vault $vault -Name 'vm-example-2' -Source 'workload' -Points 'forbidden')
                (New-TestItem -Vault $vault -Name 'vm-example-3' -Source 'workload' -Points 'vault-only')
            )
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'partial' -Reason 'rbac' -Scope @{ total = 3; inspected = 1; failed = 2 }
        }

        It 'a Resource Graph answer that is cut (resultTruncated) is partial, because items may be missing' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points 'vault-only') -Truncated
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'timeout'
            [void]$script:ReasonsSeen.Add('timeout')
        }

        It 'a Resource Graph query that fails is a failed vault (the items are unknown): unavailable(engine-error), or unavailable(rbac) for a denied read' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -GraphReply (New-PostureFailReply -Phrase 'Internal Server Error' -Code 'InternalServerError')
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
            $script:World.Vaults.Clear()
            Register-TestVault -Vault $vault -GraphReply (New-PostureFailReply)
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'rbac'
        }
    }

    Context 'the Truncated flag of the answer of the item query is a boolean: any other value is engine-error' {
        It 'reads the flag of the answer when it is <Case> as an answer that is <Kind>' -ForEach $script:TruncatedFlagCase {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            $item = New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points 'vault-only'
            Register-TestVault -Vault $vault -Item @($item)
            $answer = [ordered]@{ Rows = @($item.Row) }
            if ($Has) { $answer['Truncated'] = $Flag }
            $planted = [pscustomobject]$answer
            Mock Invoke-ScanAzGraph -MockWith ({ $planted }.GetNewClosure())
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            switch -CaseSensitive ($Kind) {
                'cut' {
                    $result.coverage.state | Should -BeExactly 'partial'
                    $result.coverage.reason | Should -BeExactly 'timeout'
                    [void]$script:ReasonsSeen.Add('timeout')
                }
                'whole' { Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 } }
                default {
                    Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
                    @(Get-Finding -Result $result).Count | Should -Be 0 -Because 'a list of items that cannot be trusted is not judged'
                    $script:Az.Calls.Count | Should -Be 0 -Because 'no recovery point is read for an item of a list that cannot be trusted'
                }
            }
        }
    }

    Context 'the zonal check, always from Options.intents' {
        It '<Label>' -ForEach $script:ZonalCase {
            $testVault = Get-TestVault -Name $Vault
            $itemList = @(if ($Points -ceq 'none-item') { } else { New-TestItem -Vault $testVault -Name 'vm-example-1' -Source 'workload' -Points $Points })
            Register-TestVault -Vault $testVault -Item $itemList
            $result = Invoke-Module -Context (New-TestContext -Region 'westus' -SubscriptionName 'workload') -Options @{ intents = @('zonal') }
            $found = @(Get-Finding -Result $result -Check 'zonal')
            if ($Finding) {
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly 'medium'
                $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.zonal' -Detail $Detail)
            }
            else { $found.Count | Should -Be 0 }
            $result.coverage.state | Should -BeExactly 'complete'
        }

        It 'a zonal intent is never taken from the context: a twin in another region and another subscription gives no zonal finding' {
            $vault = Get-TestVault -Name 'rsv-lone'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points 'vault-only')
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus' -SubscriptionName 'twin') -Options @{}
            @(Get-Finding -Result $result -Check 'zonal').Count | Should -Be 0
        }

        It 'a zonal intent on a vault whose redundancy and Cross Region Restore are Unknown is not confirmed (unavailable)' {
            $vault = Get-TestVault -Name 'rsv-unknown'
            Register-TestVault -Vault $vault
            $result = Invoke-Module -Context (New-TestContext) -Options @{ intents = @('zonal') }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }
    }

    Context 'the cross-region outcome compares the service words case-sensitively: another spelling stays Unknown' {
        It '<Label>' -ForEach $script:CrossRegionWordCase {
            $testVault = Get-TestVault -Name 'rsv-lone'
            $testVault.facts.crossRegionRestore = $RestoreWord
            $testVault.facts.redundancy = $RedundancyWord
            Register-TestVault -Vault $testVault
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            $found = @(Get-Finding -Result $result -Check 'cross-region')
            if ($Expect -ceq 'Unknown') {
                Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
                @($result.findings).Count | Should -Be 0 -Because 'a word in another spelling is not a service word: no verdict, neither a Pass nor a Fail'
            }
            elseif ($Expect -ceq 'Pass') {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                @($result.findings).Count | Should -Be 0
            }
            else {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly 'high'
                @($result.findings).Count | Should -Be 1
            }
        }
    }

    Context 'the zonal outcome compares the service words case-sensitively: another spelling stays Unknown' {
        It '<Label>' -ForEach $script:ZonalWordCase {
            $testVault = Get-TestVault -Name 'rsv-lone'
            $testVault.facts.crossRegionRestore = $RestoreWord
            $testVault.facts.redundancy = $RedundancyWord
            Register-TestVault -Vault $testVault
            $result = Invoke-Module -Context (New-TestContext) -Options @{ intents = @('zonal') }
            $found = @(Get-Finding -Result $result -Check 'zonal')
            if ($Expect -ceq 'Unknown') {
                Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
                @($result.findings).Count | Should -Be 0 -Because 'a word in another spelling is not a service word: no verdict, neither a Pass nor a Fail'
            }
            elseif ($Expect -ceq 'Pass') {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                @($result.findings).Count | Should -Be 0
            }
            else {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly 'medium'
                @($result.findings).Count | Should -Be 1
            }
        }
    }

    Context 'a finding that has several conditions keeps the parts of its detail whole and within the 80 characters of New-PostureFinding' {
        It '<Label>' -ForEach $script:DetailCase {
            $testVault = Get-TestVault -Name $Vault
            $itemList = @(
                (New-TestItem -Vault $testVault -Name 'vm-example-1' -Source 'workload' -Points 'vault-only')
                (New-TestItem -Vault $testVault -Name 'vm-example-2' -Source 'workload' -Points 'snapshot-only')
                (New-TestItem -Vault $testVault -Name 'vm-example-3' -Source 'workload' -Points 'encrypted-vault')
            )
            Register-TestVault -Vault $testVault -Item $itemList
            $options = @{}
            if (@($Intents).Count -gt 0) { $options['intents'] = $Intents }
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'twin') -Options $options
            $found = @(Get-Finding -Result $result -Check $Check)
            $found.Count | Should -Be 1
            $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check "restore-readiness.$Check" -Detail $Detail)
            $Detail.Length | Should -BeLessOrEqual 80
        }
    }

    Context 'the Cross Subscription Restore state of an item that needs it: one reader, a word that is not documented is Unknown' {
        It '<Label>' -ForEach $script:SubscriptionStateCase {
            $testVault = Get-TestVault -Name 'rsv-geo-crr-on'
            if ($StateWord -ceq '<missing>') { $testVault.facts.PSObject.Properties.Remove('crossSubscriptionRestore') }
            else { $testVault.facts.crossSubscriptionRestore = $StateWord }
            Register-TestVault -Vault $testVault -Item @(New-TestItem -Vault $testVault -Name 'vm-example-1' -Source 'workload' -Points 'vault-only')
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'twin') -Options @{}
            $found = @(Get-Finding -Result $result -Check 'cross-subscription')
            if ($Expect -ceq 'Unknown') {
                Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
                @($result.findings).Count | Should -Be 0 -Because 'a state that is not a documented word is Unknown: neither ready nor a finding'
            }
            elseif ($Expect -ceq 'Ready') {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                @($result.findings).Count | Should -Be 0
            }
            else {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly 'high'
                @($result.findings).Count | Should -Be 1
                if ($Expect -ceq 'PermanentlyDisabled') { $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.cross-subscription' -Detail 'permanently disabled (irreversible); 1 of 1 need it') }
                else { $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.cross-subscription' -Detail 'Disabled; 1 of 1 need it') }
            }
        }
    }

    Context 'the Cross Subscription Restore state of the intent of Options.intents with no item: one reader, a word that is not documented is Unknown' {
        It '<Label>' -ForEach $script:SubscriptionStateCase {
            $testVault = Get-TestVault -Name 'rsv-geo-crr-on'
            if ($StateWord -ceq '<missing>') { $testVault.facts.PSObject.Properties.Remove('crossSubscriptionRestore') }
            else { $testVault.facts.crossSubscriptionRestore = $StateWord }
            Register-TestVault -Vault $testVault
            $result = Invoke-Module -Context (New-TestContext) -Options @{ useTwinContext = $false; intents = @('cross-subscription') }
            $found = @(Get-Finding -Result $result -Check 'cross-subscription')
            if ($Expect -ceq 'Unknown') {
                Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
                @($result.findings).Count | Should -Be 0 -Because 'a state that is not a documented word is Unknown: neither ready nor a finding'
            }
            elseif ($Expect -ceq 'Ready') {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                @($result.findings).Count | Should -Be 0
            }
            else {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                $found.Count | Should -Be 1
                $found[0].severity | Should -BeExactly 'high'
                @($result.findings).Count | Should -Be 1
                if ($Expect -ceq 'PermanentlyDisabled') { $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.cross-subscription' -Detail 'permanently disabled (irreversible)') }
                else { $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.cross-subscription' -Detail 'Disabled') }
            }
        }
    }

    Context 'the recovery point words are compared case-sensitively: another spelling states no tier, so the item is a failed unit' {
        It '<Label>' -ForEach $script:RecoveryPointWordCase {
            $testVault = Get-TestVault -Name 'rsv-geo-crr-on'
            $entry = New-TestItem -Vault $testVault -Name 'vm-example-1' -Source 'workload' -Points 'vault-only'
            Register-TestVault -Vault $testVault -Item @($entry)
            $body = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:PointList.'vault-only' -Depth 10)
            $body.value[0].properties.recoveryPointTierDetails = @([pscustomobject]@{ status = $StatusWord; type = $TypeWord })
            $script:World.PointReply[$entry.Id] = New-PostureRestReply -Body $body
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'twin') -Options @{}
            if ($Expect -ceq 'Unknown') {
                Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 }
                @($result.findings).Count | Should -Be 0 -Because 'a word in another spelling states no tier: neither a vault-tier point (ready) nor a snapshot-tier one (a finding)'
            }
            elseif ($Expect -ceq 'Vault') {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                @($result.findings).Count | Should -Be 0
            }
            else {
                Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
                (@($result.findings | ForEach-Object { $_.id } | Sort-Object) -join ',') | Should -BeExactly 'restore-readiness.cross-subscription,restore-readiness.vault-tier'
            }
        }
    }

    Context 'an intent with no readable vault is unavailable, never a pass' {
        It 'no vault at all is unavailable(no-vaults-found) whatever the intents are' {
            $script:World.FactsCoverage = [pscustomobject]@{ state = 'unavailable'; reason = 'no-vaults-found' }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ intents = @('cross-region', 'zonal') }
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-vaults-found'
            @($result.findings).Count | Should -Be 0
        }

        It 'a facts list with no vault is unavailable(no-vaults-found) even when its coverage says complete' {
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-vaults-found'
        }

        It 'a facts coverage that is unavailable for another reason keeps that reason' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
            $script:World.FactsCoverage = [pscustomobject]@{ state = 'unavailable'; reason = 'rbac' }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'rbac'
        }

        It 'the only vault is unreadable (a denied read) and there is an intent: unavailable(rbac)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone' -ReadError @('rbac'))
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'rbac' -Scope @{ total = 1; inspected = 0; failed = 1 }
            @($result.findings).Count | Should -Be 0
        }

        It 'a read error that is an object with a reason is read as its reason' {
            $vault = Get-TestVault -Name 'rsv-lone'
            $vault.readErrors = @([pscustomobject]@{ reason = 'rbac'; message = 'denied' })
            Register-TestVault -Vault $vault
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'rbac'
        }

        It 'a read error of another kind is engine-error' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone' -ReadError @('something-else'))
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }

        It 'a read error written <ReadErrorWord> is not a token of the facts (rbac or timeout): engine-error, never rbac and never timeout' -ForEach @(@{ ReadErrorWord = 'RBAC' }, @{ ReadErrorWord = 'Rbac' }, @{ ReadErrorWord = 'TIMEOUT' }, @{ ReadErrorWord = 'Timeout' }) {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone' -ReadError @($ReadErrorWord))
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; timedOut = 0; failed = 1 }
            @($result.findings).Count | Should -Be 0
        }

        It 'the only vault timed out (a read error timeout) and there is an intent: unavailable(timeout), the unit timed out and did not fail' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone' -ReadError @('timeout'))
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'timeout' -Scope @{ total = 1; inspected = 0; timedOut = 1; failed = 0 }
            @($result.findings).Count | Should -Be 0
        }

        It 'a vault whose read errors are <Label> has the reason <Reason>: timeout, then rbac, then engine-error, whatever the order of the entries' -ForEach $script:ReadErrorOrderCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone' -ReadError $ReadErrors)
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            if ($Reason -ceq 'timeout') { Assert-Result -Result $result -State 'unavailable' -Reason $Reason -Scope @{ total = 1; inspected = 0; timedOut = 1; failed = 0 } }
            else { Assert-Result -Result $result -State 'unavailable' -Reason $Reason -Scope @{ total = 1; inspected = 0; timedOut = 0; failed = 1 } }
            @($result.findings).Count | Should -Be 0
        }

        It 'two vaults, one denied and one that timed out, are partial(timeout), not partial(rbac), and keep the finding of the readable vault' {
            $readable = Get-TestVault -Name 'rsv-lone'
            Register-TestVault -Vault $readable
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lrs' -ReadError @('rbac'))
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-zrs' -ReadError @('timeout'))
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'partial' -Reason 'timeout' -Scope @{ total = 3; inspected = 1; timedOut = 1; failed = 1 }
            $found = @(Get-Finding -Result $result -Check 'cross-region')
            $found.Count | Should -Be 1
            $found[0].resourceRef | Should -BeExactly $readable.id
        }

        It 'two vaults, one readable and one denied, are partial(rbac) and keep the finding of the readable one' {
            $readable = Get-TestVault -Name 'rsv-lone'
            $denied = Get-TestVault -Name 'rsv-lrs' -ReadError @('rbac')
            Register-TestVault -Vault $readable
            Register-TestVault -Vault $denied
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'partial' -Reason 'rbac' -Scope @{ total = 2; inspected = 1; failed = 1 }
            $found = @(Get-Finding -Result $result -Check 'cross-region')
            $found.Count | Should -Be 1
            $found[0].resourceRef | Should -BeExactly $readable.id
        }

        It 'an unreadable vault with no intent at all is not a unit (nothing is judged, so nothing is claimed)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone' -ReadError @('rbac'))
            $result = Invoke-Module -Context (New-TestContext -Region 'westus') -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0; failed = 0 }
        }

        It 'a vault limit of Get-VaultFacts (partial, vault-limit) is partial(vault-limit) even when every vault read fine' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
            $script:World.FactsCoverage = [pscustomobject]@{ state = 'partial'; reason = 'vault-limit' }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'partial' -Reason 'vault-limit' -Scope @{ total = 1; inspected = 1 }
        }

        It '<Label>' -ForEach $script:FactsReasonCase {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
            $script:World.FactsCoverage = [pscustomobject]@{ state = $CoverageState; reason = $ReasonWord }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            if ($CoverageState -ceq 'partial') { Assert-Result -Result $result -State 'partial' -Reason $Expect -Scope @{ total = 1; inspected = 1 } }
            else { Assert-Result -Result $result -State 'unavailable' -Reason $Expect }
            @($result.findings).Count | Should -Be 0
        }

        It '<Label>, and the artifact holds the vault only when its type is documented' -ForEach $script:VaultTypeCase {
            $vault = Get-TestVault -Name $VaultName
            if ($TypeWord -ceq '<missing>') { $vault.PSObject.Properties.Remove('type') } else { $vault.type = $TypeWord }
            Register-TestVault -Vault $vault
            $context = New-TestContext -Region 'eastus'
            $result = Invoke-Module -Context $context -Options @{}
            if ($Judged) { Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 } }
            else { Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error' -Scope @{ total = 1; inspected = 0; failed = 1 } }
            @($result.findings).Count | Should -Be 0
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw
            @((ConvertFrom-Json -InputObject $artifactText).vaults).Count | Should -Be $(if ($Judged) { 1 } else { 0 })
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
        }

        It 'a facts coverage that is missing or has a state that the module does not know is never complete' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
            foreach ($coverage in @([pscustomobject]@{}, [pscustomobject]@{ state = 'bogus' }, [pscustomobject]@{ state = 'COMPLETE' })) {
                $script:World.FactsCoverage = $coverage
                $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
                $result.coverage.state | Should -Not -BeExactly 'complete'
                (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            }
        }

        It 'a facts coverage with <Label> ends the module unavailable(engine-error) with no read after the facts: the group rule, the same word as the vault modules and the inventory give' -ForEach $script:UnknownStateCase {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload')
            $script:World.FactsCoverage = $Coverage
            $context = New-TestContext -Region 'eastus'
            $result = Invoke-Module -Context $context -Options @{ intents = @('cross-region', 'cross-subscription', 'zonal') }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
            @($result.findings).Count | Should -Be 0 -Because 'a vault list that came with a coverage that nobody understands is not judged'
            $script:Az.Calls.Count | Should -Be 0 -Because 'an unknown state of the facts is not read any further: no query of the protected items and no read of a recovery point follow the facts'
            Should -Invoke Get-VaultFacts -Times 1 -Exactly
            Should -Not -Invoke New-PostureFinding
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
        }

        It 'a facts coverage that is null, and a state that is null, end the module unavailable(engine-error) with no read after the facts' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload')
            foreach ($coverage in @($null, [pscustomobject]@{ state = $null })) {
                $script:Az.Calls.Clear()
                $script:World.FactsCoverage = $coverage
                $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ intents = @('cross-region', 'cross-subscription', 'zonal') }
                Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
                @($result.findings).Count | Should -Be 0
                $script:Az.Calls.Count | Should -Be 0
            }
        }

        It 'the known states are not the unknown one: complete reads on, partial and unavailable keep their own reasons (the control of the rows above)' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload')
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ intents = @('cross-region') }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
            @($script:Az.Calls).Count | Should -BeGreaterThan 0 -Because 'a state that the module knows is read on: this is what the unknown state must not do'
        }

        It 'a throw of Get-VaultFacts is unavailable(engine-error), never a throw and never a pass' {
            Mock Get-VaultFacts { throw 'the vault read failed' }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ intents = @('cross-region') }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }

        It 'a ScanDeadlineExceeded from Get-VaultFacts is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Mock Get-VaultFacts { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{} } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }

        It 'a baseline that cannot be read is unavailable(baseline-invalid), and any other failure of the baseline read is engine-error' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            Mock Read-PostureBaseline { throw ([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('the baseline is invalid'), 'BaselineInvalid', [System.Management.Automation.ErrorCategory]::InvalidData, $null)) }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'baseline-invalid'
            Mock Read-PostureBaseline { throw 'something else' }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }

        It 'a baseline error id written <ErrorId> is not BaselineInvalid: unavailable(engine-error), never baseline-invalid' -ForEach @(@{ ErrorId = 'baselineinvalid' }, @{ ErrorId = 'BASELINEINVALID' }) {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            Mock Read-PostureBaseline -MockWith ({ throw ([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('the baseline is invalid'), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $null)) }.GetNewClosure())
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }

        It 'a New-PostureFinding that throws is unavailable(engine-error)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            Mock New-PostureFinding { throw 'no such check' }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }
    }

    Context 'the cap of Options.maxItems and the skipped count' {
        It 'reads at most maxItems recovery point lists and counts the excess items in skipped' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            $items = @(1..5 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' -Points 'snapshot-only' })
            Register-TestVault -Vault $vault -Item $items
            $result = Invoke-Module -Context (New-TestContext) -Options @{ maxItems = 2 }
            @(Get-PointCall).Count | Should -Be 2
            Assert-Result -Result $result -State 'partial' -Reason 'customer-config' -Scope @{ total = 5; inspected = 2; skipped = 3; failed = 0; timedOut = 0 }
            $result.coverage.fraction | Should -Be 0.4
            (Get-Finding -Result $result -Check 'vault-tier')[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.vault-tier' -Detail '2 of 2 item(s) have no vault-tier recovery point')
        }

        It 'the default cap is 50: 51 items give 50 reads and one skipped item' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            $items = @(1..51 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' -Points 'vault-only' })
            Register-TestVault -Vault $vault -Item $items
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            @(Get-PointCall).Count | Should -Be 50
            Assert-Result -Result $result -State 'partial' -Reason 'customer-config' -Scope @{ total = 51; inspected = 50; skipped = 1 }
        }

        It 'a cap equal to the number of items is complete (the bound is inclusive)' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(1..3 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' -Points 'vault-only' })
            $result = Invoke-Module -Context (New-TestContext) -Options @{ maxItems = 3 }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 3; inspected = 3; skipped = 0 }
            @(Get-PointCall).Count | Should -Be 3
        }

        It 'the cap counts the items of all vaults together, in the order of the vault ids' {
            $first = Get-TestVault -Name 'rsv-geo-crr-on'
            $second = Get-TestVault -Name 'rsv-lrs'
            Register-TestVault -Vault $second -Item @(1..3 | ForEach-Object { New-TestItem -Vault $second -Name "vm-second-$_" -Source 'workload' -Points 'vault-only' })
            Register-TestVault -Vault $first -Item @(1..3 | ForEach-Object { New-TestItem -Vault $first -Name "vm-first-$_" -Source 'workload' -Points 'vault-only' })
            $result = Invoke-Module -Context (New-TestContext) -Options @{ maxItems = 4 }
            @(Get-PointCall).Count | Should -Be 4
            Assert-Result -Result $result -State 'partial' -Reason 'customer-config' -Scope @{ total = 6; inspected = 4; skipped = 2 }
            (@(Get-PointCall | ForEach-Object { $_.Url }) -join '|') | Should -BeLike '*rsv-geo-crr-on*rsv-geo-crr-on*rsv-geo-crr-on*rsv-lrs*' -Because 'the vault whose id sorts first is read first'
        }

        It 'a vault with no item, with an intent, is one unit and needs no recovery point read' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            @(Get-PointCall).Count | Should -Be 0
        }

        It 'the items are taken in the ordinal order of their ids, on every machine: with a cap of 1 the item vmb-1 is read before vm_a-1' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @((New-TestItem -Vault $vault -Name 'vm_a-1' -Source 'workload' -Points 'vault-only'), (New-TestItem -Vault $vault -Name 'vmb-1' -Source 'workload' -Points 'vault-only'))
            $null = Invoke-Module -Context (New-TestContext) -Options @{ maxItems = 1 }
            @(Get-PointCall).Count | Should -Be 1
            (Get-PointCall)[0].Url | Should -BeLike '*vmb-1*' -Because 'the ids are ordered without the rules of a culture: the underscore sorts after the letters'
        }

        It 'a vault with items and no intent is not a unit and no recovery point is read' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'twin' -Points 'snapshot-only')
            $result = Invoke-Module -Context (New-TestContext -SubscriptionName 'twin') -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 0; inspected = 0 }
            @(Get-PointCall).Count | Should -Be 0
            @(Get-GraphCall).Count | Should -Be 1 -Because 'the items are read once, to learn their source subscriptions'
        }
    }

    Context 'the deadline' {
        It 'with a deadline that has passed it returns a valid result, raises nothing and calls no az' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points 'vault-only')
            $result = Invoke-Module -Context (New-TestContext -Deadline ([datetime]::UtcNow.AddSeconds(-1))) -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -Not -BeExactly 'complete'
            $script:Az.Calls.Count | Should -Be 0 -Because 'the wrapper refuses a call after the deadline before az starts'
        }

        It 'a deadline that passes after the items were read leaves the remaining items timed out: partial(timeout)' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(1..3 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' -Points 'vault-only' })
            $context = New-TestContext
            $script:World.OnGraph = ({ $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }.GetNewClosure())
            $result = Invoke-Module -Context $context -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'timeout' -Scope @{ total = 3; inspected = 0; timedOut = 3; failed = 0 }
            @(Get-PointCall).Count | Should -Be 0
        }

        It 'after the read of one recovery point list hit the deadline, the other items are not tried: the wrapper is called once' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(1..3 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' -Points 'vault-only' })
            Mock Invoke-ScanAzRest { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            $result = Invoke-Module -Context (New-TestContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'timeout' -Scope @{ total = 3; inspected = 0; timedOut = 3; failed = 0 }
            Should -Invoke Invoke-ScanAzRest -Times 1 -Exactly
        }

        It 'a ScanDeadlineExceeded from the baseline read is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            Mock Read-PostureBaseline { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{} } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }

        It 'a ScanDeadlineExceeded from the Resource Graph query of the items is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
            Mock Invoke-ScanAzGraph { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext) -Options @{} } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }

        It 'a ScanDeadlineExceeded from New-PostureFinding is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            Mock New-PostureFinding { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{} } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }

        It 'a ScanDeadlineExceeded from Resolve-PostureOverride is not swallowed: the orchestrator maps it to unavailable(timeout)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            Mock Resolve-PostureOverride { throw (New-Object -TypeName ScanDeadlineExceeded -ArgumentList 'deadline') }
            { Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ overrides = @(@{ checkId = 'restore-readiness.cross-region' }) } } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }
    }

    Context 'the module only reads' {
        It 'every call that the fake az recorded is a GET of a recovery point list or a POST of a Resource Graph query, on management.azure.com, at the pinned api-versions' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-TestVault -Vault $vault -Item @(1..3 | ForEach-Object { New-TestItem -Vault $vault -Name "vm-example-$_" -Source 'workload' -Points 'snapshot-only' })
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            $script:Az.Calls.Count | Should -Be 4
            foreach ($call in $script:Az.Calls) {
                $call.Method | Should -BeIn @('GET', 'POST')
                $call.Url | Should -Match '\Ahttps://management\.azure\.com/'
                if ($call.Method -ceq 'GET') {
                    $call.Url | Should -Match '/recoveryPoints\?api-version=2026-10-01\z'
                    $call.Body | Should -BeNullOrEmpty
                }
                else {
                    $call.Url | Should -BeExactly 'https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01'
                    $query = [string](ConvertFrom-Json -InputObject $call.Body).query
                    $query | Should -Match '\Arecoveryservicesresources\s*\r?\n\| where '
                    $query | Should -Not -Match '(?i)\.(set|append|ingest|drop|alter|create|delete)\b'
                    $query | Should -Not -Match ';'
                }
            }
            @(Get-GraphCall).Count | Should -Be 1 -Because 'one query for the one vault, not one for each item'
            @(Get-PointCall).Count | Should -Be 3
            $result.coverage.state | Should -BeExactly 'complete'
        }

        It 'the Resource Graph query is scoped to one subscription: the one of the vault' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on' -SubscriptionName 'other'
            Register-TestVault -Vault $vault
            $null = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            $body = ConvertFrom-Json -InputObject (Get-GraphCall)[0].Body
            @($body.subscriptions).Count | Should -Be 1
            $body.subscriptions[0] | Should -BeExactly $script:Sub['other']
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
    }

    Context 'the findings' {
        It 'carry the id of the check, a vault id as resourceRef, and never a name, an id or a key of an item or of the VM that it protects' {
            $vault = Get-TestVault -Name 'rsv-lone'
            $items = @(
                (New-TestItem -Vault $vault -Name 'vm-secret-name-1' -Source 'workload' -Points 'snapshot-only')
                (New-TestItem -Vault $vault -Name 'vm-secret-name-2' -Source 'workload' -Points 'encrypted-vault')
            )
            Register-TestVault -Vault $vault -Item $items
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            @($result.findings).Count | Should -BeGreaterThan 2
            $text = ConvertTo-Json -InputObject $result -Depth 20 -Compress
            foreach ($forbidden in @('vm-secret-name', 'iaasvmcontainerv2', 'protectedItems', 'rg-source-example', $script:Sub['workload'], '1100000000000')) {
                $text.IndexOf($forbidden, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeLessThan 0 -Because "the result must not hold '$forbidden'"
            }
            foreach ($finding in @($result.findings)) {
                $finding.id | Should -BeLike 'restore-readiness.*'
                $finding.resourceRef | Should -BeExactly $vault.id
            }
        }

        It 'carry the severity that the baseline gives and the remediation that the baseline holds' {
            $vault = Get-TestVault -Name 'rsv-lrs'
            Register-TestVault -Vault $vault
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            $finding = (Get-Finding -Result $result -Check 'cross-region')[0]
            $finding.severity | Should -BeExactly $script:Baseline.checks['restore-readiness.cross-region'].severity
            $finding.remediation | Should -BeExactly $script:Baseline.checks['restore-readiness.cross-region'].remediation
            Should -Invoke New-PostureFinding -Times 1 -Exactly -ParameterFilter { $Check -ceq 'restore-readiness.cross-region' -and $Vault.id -ceq $vault.id -and $Baseline.id -ceq 'forge-protection-baseline' }
        }

        It 'a vault in order: the findings are ordered by vault id, then by check id (a stable report)' {
            $zulu = Get-TestVault -Name 'rsv-lrs'
            $alpha = Get-TestVault -Name 'rsv-lone'
            Register-TestVault -Vault $zulu
            Register-TestVault -Vault $alpha
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            (@($result.findings | ForEach-Object { $_.resourceRef }) -join '|') | Should -BeExactly ($alpha.id + '|' + $zulu.id) -Because 'rsv-lone sorts before rsv-lrs'
        }
    }

    Context 'the overrides (Resolve-PostureOverride is in ProtectionPosture.psm1; the module calls it)' {
        It 'with Options.overrides it passes the findings and the overrides to Resolve-PostureOverride and keeps what it returns' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $override = @{ checkId = 'restore-readiness.cross-region'; vaultId = '*'; reason = 'accepted for the test'; approvedBy = 'a person'; approvedAtUtc = '2026-11-09T00:00:00Z'; expiresUtc = '2026-12-01T00:00:00Z' }
            Mock Resolve-PostureOverride {
                $lowered = @($Findings | ForEach-Object { $copy = [pscustomobject]@{} ; foreach ($p in $_.PSObject.Properties) { Add-Member -InputObject $copy -NotePropertyName $p.Name -NotePropertyValue $p.Value }; $copy.severity = 'info'; $copy })
                [pscustomobject]@{ findings = $lowered; applied = @([pscustomobject]@{ checkId = 'restore-readiness.cross-region'; vaultId = '*'; reason = 'accepted for the test' }); rejected = @() }
            }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ overrides = @($override) }
            Should -Invoke Resolve-PostureOverride -Times 1 -Exactly -ParameterFilter { @($Findings).Count -eq 1 -and $Findings[0].id -ceq 'restore-readiness.cross-region' -and @($Overrides).Count -eq 1 -and $Overrides[0].checkId -ceq 'restore-readiness.cross-region' }
            (Get-Finding -Result $result -Check 'cross-region')[0].severity | Should -BeExactly 'info'
            $artifact = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $script:Context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw)
            @($artifact.overrides).Count | Should -Be 1
            $artifact.overrides[0].checkId | Should -BeExactly 'restore-readiness.cross-region'
        }

        It 'a rejected override comes back as the override-invalid finding that the function adds, and the module keeps it' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            Mock Resolve-PostureOverride {
                $extra = [pscustomobject]@{ id = 'override-invalid'; severity = 'medium'; category = 'posture'; title = 'override-invalid: expired'; remediation = 'Renew or remove the override.' }
                [pscustomobject]@{ findings = @(@($Findings) + @($extra)); applied = @(); rejected = @([pscustomobject]@{ checkId = 'restore-readiness.cross-region'; vaultId = '*'; reason = 'expired' }) }
            }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ overrides = @(@{ checkId = 'restore-readiness.cross-region'; vaultId = '*' }) }
            (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'restore-readiness.cross-region,override-invalid'
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        }

        It 'without Options.overrides, or with an empty list, Resolve-PostureOverride is not called' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $null = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{}
            $null = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ overrides = @() }
            Should -Invoke Resolve-PostureOverride -Times 0 -Exactly
        }

        It 'a throw of Resolve-PostureOverride is unavailable(engine-error)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            Mock Resolve-PostureOverride { throw 'boom' }
            $result = Invoke-Module -Context (New-TestContext -Region 'eastus') -Options @{ overrides = @(@{ checkId = 'x' }) }
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
        }
    }

    Context 'the artifact posture/restore-readiness.json' {
        It 'is written under the artifacts directory, once, with the members of the module artifact' {
            $vault = Get-TestVault -Name 'rsv-lone'
            Register-TestVault -Vault $vault
            $context = New-TestContext -Region 'eastus'
            $result = Invoke-Module -Context $context -Options @{}
            $path = Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json'
            Test-Path -LiteralPath $path -PathType Leaf | Should -BeTrue
            @(Get-ChildItem -LiteralPath $context.ArtifactsDir -Recurse -File).Count | Should -Be 1
            $artifactText = Get-Content -LiteralPath $path -Raw
            $artifact = ConvertFrom-Json -InputObject $artifactText
            (@($artifact.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'checkedAt,coverage,findings,moduleId,overrides,vaults'
            $artifact.moduleId | Should -BeExactly 'restore-readiness'
            $artifactText | Should -Match '"checkedAt":\s*"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"' -Because 'ConvertFrom-Json turns the instant into a DateTime, so the text is what states the form'
            @($artifact.findings).Count | Should -Be 1
            $artifact.findings[0].id | Should -BeExactly 'restore-readiness.cross-region'
            $artifact.coverage.state | Should -BeExactly $result.coverage.state
            @($artifact.overrides).Count | Should -Be 0
            @($artifact.vaults).Count | Should -Be 1
            $artifact.vaults[0].id | Should -BeExactly $vault.id
            $artifact.vaults[0].type | Should -BeExactly 'Microsoft.RecoveryServices/vaults'
            $artifact.vaults[0].redundancy | Should -BeExactly 'GeoRedundant'
            $artifact.vaults[0].crossRegionRestore | Should -BeExactly 'Disabled'
            $artifact.vaults[0].crossSubscriptionRestore | Should -BeExactly 'Enabled'
        }

        It 'holds the facts that the module owns and nothing else of the vault (no name, no location)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $context = New-TestContext -Region 'eastus'
            $null = Invoke-Module -Context $context -Options @{}
            $artifact = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw)
            (@($artifact.vaults[0].PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'crossRegionRestore,crossSubscriptionRestore,id,redundancy,type'
        }

        It '<Label>, and the artifact is valid under the closed schema of the module artifact' -ForEach $script:ArtifactWordCase {
            $vault = Get-TestVault -Name 'rsv-lone'
            if ($Word -ceq '<missing>') { $vault.facts.PSObject.Properties.Remove($Fact) } else { $vault.facts.$Fact = $Word }
            Register-TestVault -Vault $vault
            $context = New-TestContext -Region 'eastus'
            $null = Invoke-Module -Context $context -Options @{}
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw
            (ConvertFrom-Json -InputObject $artifactText).vaults[0].$Fact | Should -BeExactly $Expected
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
        }

        It 'a vault that has a read error is written with Unknown facts, whatever its facts say' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on' -ReadError @('rbac'))
            $context = New-TestContext -Region 'eastus'
            $null = Invoke-Module -Context $context -Options @{}
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw
            $written = (ConvertFrom-Json -InputObject $artifactText).vaults[0]
            (@('redundancy', 'crossRegionRestore', 'crossSubscriptionRestore') | ForEach-Object { $written.$_ }) -join ',' | Should -BeExactly 'Unknown,Unknown,Unknown'
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
        }

        It 'is written for a not-applicable result too, with no vault' {
            $context = New-TestContext -Manifest (New-ProviderManifest -Source @{ backupProvider = 'restic' })
            $null = Invoke-Module -Context $context -Options @{}
            $artifact = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw)
            $artifact.coverage.state | Should -BeExactly 'not-applicable'
            @($artifact.vaults).Count | Should -Be 0
        }

        It 'is not written when the module answers -Preflight' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $context = New-TestContext -Region 'eastus'
            $null = Invoke-Module -Context $context -Options @{} -Preflight
            Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
        }

        It 'a missing artifacts directory that cannot be created does not stop the module (the result is still returned)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $blocker = Join-Path $TestDrive 'a-file-in-the-way'
            [System.IO.File]::WriteAllText($blocker, 'x')
            $context = New-TestContext -Region 'eastus'
            $context.ArtifactsDir = Join-Path $blocker 'artifacts'
            $result = Invoke-Module -Context $context -Options @{}
            Assert-Result -Result $result -State 'complete'
        }

        It 'writes nothing outside the artifacts directory (the whole of TestDrive holds the one file)' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-lone')
            $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName })
            $context = New-TestContext -Region 'eastus'
            $null = Invoke-Module -Context $context -Options @{}
            $new = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName } | Where-Object { $_ -notin $before })
            $new.Count | Should -Be 1
            $new[0] | Should -BeExactly (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json')
        }
    }

    Context '-Preflight' {
        It 'answers rows of the documented shape with no side effect, and the prerequisite row passes when a vault is found' {
            Register-TestVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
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

    Context 'the documents that the rules rest on' {
        It 'a recorded quote of the restore constraints holds every sentence that the cross-subscription, cross-region and zonal rules rest on' {
            $quote = Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'api' 'docs' 'cross-restore-constraints.json'
            if (-not (Test-Path -LiteralPath $quote -PathType Leaf)) {
                Set-ItResult -Skipped -Because 'the recorded quote of the documentation is not part of this repository'
                return
            }
            $document = Get-Content -LiteralPath $quote -Raw | ConvertFrom-Json
            $document.source | Should -BeExactly 'documentation'
            foreach ($sentence in @(
                    'Cross Region Restore is supported only for a Recovery Services vault that uses the GRS replication type',
                    'Snapshot-tier recovery points can be restored only in the protected VM subscription',
                    'Vault-tier recovery points can be restored in the protected VM subscription or the vault subscription',
                    'To restore a vault-tier recovery point to another subscription, the Cross Subscription Restore property must be enabled',
                    'ADE encrypted VMs, and VMs with CMK encrypted disks',
                    'CSR once permanently disabled on a vault can''t be re-enabled because it''s an irreversible operation',
                    'Zone Redundant Storage (ZRS)',
                    'Cross Zonal Restore is supported from secondary regions. It''s unsupported from snapshots restore point. It''s unsupported for Encrypted Azure VMs')) {
                $document.quote.Contains($sentence, [System.StringComparison]::Ordinal) | Should -BeTrue -Because "the quote must hold: $sentence"
            }
        }
    }

    Context 'the words of the module claim only what it can see' {
        It 'the help of the script says that an ADE flag and an unmanaged-disk flag are read, that CMK-encrypted disks cannot be seen in a recovery point, and it never says that the module detects CMK' {
            $text = [regex]::Replace([System.IO.File]::ReadAllText($script:ScriptPath), '\s+', ' ')
            $text.Contains('isSourceVMEncrypted', [System.StringComparison]::Ordinal) | Should -BeTrue
            $text.Contains('isManagedVirtualMachine', [System.StringComparison]::Ordinal) | Should -BeTrue
            $text.Contains('CMK-encrypted disks cannot be seen in a recovery point', [System.StringComparison]::Ordinal) | Should -BeTrue -Because 'no field of a recovery point names a customer-managed key, so this check cannot clear such a VM'
            $text.Contains('ADE or CMK', [System.StringComparison]::Ordinal) | Should -BeFalse -Because 'the module reads the ADE flag and cannot see CMK'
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
            $script:Descriptor.id | Should -BeExactly 'restore-readiness'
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
            $script:Descriptor.implementation.script | Should -BeExactly 'restore-readiness.ps1'
            Test-Path -LiteralPath (Join-Path (Split-Path -Parent $script:ScriptPath) $script:Descriptor.implementation.script) -PathType Leaf | Should -BeTrue
            (Split-Path -Leaf $script:DescriptorPath) | Should -BeExactly ($script:Descriptor.id + '.json')
        }

        It 'is enabled and advisory in the five CELL types and required in none' {
            $byType = $script:Descriptor.defaults.byCellType
            (@($byType.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
            foreach ($type in $byType.PSObject.Properties) {
                $type.Value.enabled | Should -BeTrue -Because $type.Name
                $type.Value.mode | Should -BeExactly 'advisory' -Because $type.Name
                $type.Value.required | Should -BeFalse -Because $type.Name
            }
        }

        It 'has the roles that the descriptor names: Backup Reader on the vault and Reader on the subscription, nothing that writes, and no custom role' {
            $roles = @($script:Descriptor.identityRoles)
            $roles.Count | Should -Be 2
            ($roles | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.name, $_.scope }) -join ',' | Should -BeExactly 'builtin|Backup Reader|vault,builtin|Reader|subscription'
            foreach ($role in $roles) { $role.PSObject.Properties.Name | Should -Not -Contain 'actions' }
        }

        It 'costs nothing, contacts no host beyond the runner baseline and retires nothing; its documents are S05, S07 and S12' {
            $script:Descriptor.billing.model | Should -BeExactly 'none'
            @($script:Descriptor.egress).Count | Should -Be 0
            @($script:Descriptor.retires).Count | Should -Be 0
            (@($script:Descriptor.docs) -join ',') | Should -BeExactly 'S05,S07,S12'
        }

        It 'declares the option defaults intents [], maxItems 50, useTwinContext true and overrides []' {
            $defaults = $script:Descriptor.options.defaults
            (@($defaults.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'intents,maxItems,overrides,useTwinContext'
            @($defaults.intents).Count | Should -Be 0
            $defaults.maxItems | Should -Be 50
            $defaults.useTwinContext | Should -BeTrue
            @($defaults.overrides).Count | Should -Be 0
        }

        It 'has a closed options schema with the four options of the descriptor (useTwinContext) and the six members of an override' {
            $schema = $script:Descriptor.options.schema
            $schema.additionalProperties | Should -BeFalse
            (@($schema.properties.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'intents,maxItems,overrides,useTwinContext'
            $schema.properties.overrides.maxItems | Should -Be 50
            $schema.properties.overrides.items.additionalProperties | Should -BeFalse
            (@($schema.properties.overrides.items.properties.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'approvedAtUtc,approvedBy,checkId,expiresUtc,reason,vaultId'
            $schema.properties.maxItems.minimum | Should -Be 1
            $schema.properties.maxItems.maximum | Should -Be 500
            $schema.properties.useTwinContext.type | Should -BeExactly 'boolean'
            (@($schema.properties.intents.items.enum | Sort-Object) -join ',') | Should -BeExactly 'cross-region,cross-subscription,zonal'
        }

        It 'accepts its own defaults and the documented examples, and refuses an unknown option, a bad bound, an unknown intent, a text for a boolean and 51 overrides' {
            $valid = @(
                '{}'
                (ConvertTo-Json -InputObject $script:Descriptor.options.defaults -Depth 10 -Compress)
                '{"intents":["cross-region","zonal"],"maxItems":500,"useTwinContext":false}'
                '{"overrides":[{"checkId":"restore-readiness.zonal","vaultId":"*","reason":"r","approvedBy":"p","approvedAtUtc":"2026-11-09T00:00:00Z","expiresUtc":"2026-12-01T00:00:00Z"}]}'
            )
            foreach ($text in $valid) { (Test-Json -Json $text -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue -Because $text }
            $fifty1 = '{"overrides":[' + ((1..51 | ForEach-Object { '{}' }) -join ',') + ']}'
            $invalid = @(
                '{"bogus":1}'
                '{"maxItems":0}'
                '{"maxItems":501}'
                '{"maxItems":"7"}'
                '{"intents":["bogus"]}'
                '{"intents":["cross-region","cross-region"]}'
                '{"useTwinContext":"true"}'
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

# The module against the real library: the real Get-VaultFacts reads the vaults from a fake Resource Graph and a fake Resource Guard proxy list, the real
# Read-PostureBaseline reads the real baseline, the real New-PostureFinding and Resolve-PostureOverride build and judge the findings, and the artifact is checked against the
# real posture-module-artifact.schema.json and read by the real reader of Get-ProtectionPosture. The doubles of the Describe above are what the other tests run against; this one
# keeps them equal to the real functions.
Describe 'restore-readiness against the real library' {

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
            $arguments = @{ Region = 'eastus'; SubscriptionName = 'vault'; SourceGroup = 'posture-scope' }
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
        $script:World.PointReply.Clear()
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

    Context 'the finding of the real New-PostureFinding for a vault that the real Get-VaultFacts read' {
        It 'has the severity, category, title, remediation and resourceRef that the real function gives, and the double of the tests gives the same finding' {
            $vault = Get-TestVault -Name 'rsv-lone'
            Register-RealVault -Vault $vault
            $result = Invoke-Module -Context (New-RealContext) -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
            $found = @(Get-Finding -Result $result -Check 'cross-region')
            $found.Count | Should -Be 1
            $detail = 'Cross Region Restore Disabled, GeoRedundant; westus to eastus'
            $real = New-PostureFinding -Check 'restore-readiness.cross-region' -Vault $vault -Baseline (Read-PostureBaseline -Path $script:RealBaselinePath) -Detail $detail
            $double = New-PostureFindingDouble -Check 'restore-readiness.cross-region' -Vault $vault -Baseline $script:Baseline -Detail $detail
            (@($found[0].PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,severity,category,title,resourceRef,remediation'
            foreach ($member in @('id', 'severity', 'category', 'title', 'resourceRef', 'remediation')) {
                $found[0].$member | Should -BeExactly $real.$member -Because "the member $member of the finding is the one of the real New-PostureFinding"
                $double.$member | Should -BeExactly $real.$member -Because "the member $member of the double of the tests is the one of the real New-PostureFinding"
            }
            $found[0].severity | Should -BeExactly 'high'
            $found[0].category | Should -BeExactly 'recovery'
            $found[0].resourceRef | Should -BeExactly $vault.id
        }

        It 'reads the vault facts once: one Resource Graph query of the vaults in the subscription of the run, one proxy list for the vault, and nothing but GET and the query POST' {
            Register-RealVault -Vault (Get-TestVault -Name 'rsv-lone')
            $null = Invoke-Module -Context (New-RealContext) -Options @{}
            $post = @($script:Az.Calls | Where-Object { [string]::Equals($_.Method, 'POST', [System.StringComparison]::Ordinal) })
            $listing = @($post | Where-Object { ([string](ConvertFrom-Json -InputObject $_.Body).query).StartsWith('resources', [System.StringComparison]::Ordinal) })
            $listing.Count | Should -Be 1
            (@((ConvertFrom-Json -InputObject $listing[0].Body).subscriptions) -join ',') | Should -BeExactly $script:Sub['vault']
            @($script:Az.Calls | Where-Object { [string]::Equals($_.Method, 'GET', [System.StringComparison]::Ordinal) -and $_.Url.Contains('/backupResourceGuardProxies?') }).Count | Should -Be 1
            @($script:Az.Calls | Where-Object { -not ([string]::Equals($_.Method, 'GET', [System.StringComparison]::Ordinal) -or [string]::Equals($_.Method, 'POST', [System.StringComparison]::Ordinal)) }).Count | Should -Be 0
        }

        It 'hands the module the canonical word of each fact whatever the case of the service answer, so the verdict, the finding and the artifact are those of the canonical word' {
            $vault = Get-TestVault -Name 'rsv-lone'
            Register-RealVault -Vault $vault
            $properties = $script:World.VaultRow[0].properties
            $properties.redundancySettings.standardTierStorageRedundancy = 'GEOREDUNDANT'
            $properties.redundancySettings.crossRegionRestore = 'disabled'
            $properties.restoreSettings.crossSubscriptionRestoreSettings.crossSubscriptionRestoreState = 'ENABLED'
            $script:World.VaultListReply = New-PostureGraphReply -Row $script:World.VaultRow.ToArray()
            $context = New-RealContext
            $result = Invoke-Module -Context $context -Options @{}
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; failed = 0 }
            $found = @(Get-Finding -Result $result -Check 'cross-region')
            $found.Count | Should -Be 1
            $found[0].title | Should -BeExactly (Get-PostureTestTitle -Baseline $script:Baseline -Check 'restore-readiness.cross-region' -Detail 'Cross Region Restore Disabled, GeoRedundant; westus to eastus')
            $written = (ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw)).vaults[0]
            (@('redundancy', 'crossRegionRestore', 'crossSubscriptionRestore') | ForEach-Object { $written.$_ }) -join ',' | Should -BeExactly 'GeoRedundant,Disabled,Enabled'
        }

        It 'a Resource Guard proxy list that is denied is a read error of the vault (rbac) in the real library, so the module reads the vault as unreadable: unavailable(rbac), never a pass' {
            $vault = Get-TestVault -Name 'rsv-geo-crr-on'
            Register-RealVault -Vault $vault
            $script:World.ProxyReply[$vault.id] = New-PostureFailReply -Phrase 'Forbidden' -Code 'AuthorizationFailed'
            $result = Invoke-Module -Context (New-RealContext) -Options @{}
            Assert-Result -Result $result -State 'unavailable' -Reason 'rbac' -Scope @{ total = 1; inspected = 0; failed = 1 }
            @($result.findings).Count | Should -Be 0
        }
    }

    Context 'the artifact against the real schema of the module artifact and the real reader of Get-ProtectionPosture' {
        It '<Label> writes an artifact that is valid under the closed schema, is read by the real reader, and holds no item name, key address or tenant' -ForEach $script:RealArtifactCase {
            if ($Kind -ceq 'complete') {
                $vault = Get-TestVault -Name 'rsv-geo-crr-on'
                Register-RealVault -Vault $vault -Item @(New-TestItem -Vault $vault -Name 'vm-example-1' -Source 'workload' -Points 'snapshot-only')
            }
            elseif ($Kind -ceq 'partial') {
                Register-RealVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on')
                Register-RealVault -Vault (Get-TestVault -Name 'rsv-geo-crr-on-redundancy-unknown')
            }
            $context = if ($Kind -ceq 'not-applicable') { New-RealContext -Manifest (New-ProviderManifest -Source @{ backupProvider = 'restic' }) } else { New-RealContext }
            $result = Invoke-Module -Context $context -Options @{}
            $result.coverage.state | Should -BeExactly $Kind
            if ($Kind -ceq 'complete') { (@(Get-Finding -Result $result | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'restore-readiness.cross-subscription,restore-readiness.vault-tier' -Because 'an item with snapshot-tier points only fails both checks, even for a twin in the subscription of the vault' }
            if ($Kind -ceq 'partial') { Assert-Result -Result $result -State 'partial' -Reason 'engine-error' -Scope @{ total = 2; inspected = 1; failed = 1 } }
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
            $read = & (Get-Module -Name ProtectionPosture) { param($directory) Read-ModuleArtifact -ArtifactsDir $directory -ModuleId 'restore-readiness' } $context.ArtifactsDir
            $read.coverage.state | Should -BeExactly $Kind
            $artifactText | Should -Not -Match 'vm-example|keyUri|vault\.azure\.net' -Because 'no item name and no key address'
            [regex]::Matches($artifactText, '(?<!/subscriptions/)[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}').Count | Should -Be 0 -Because 'no GUID but the subscription of a vault id (so no tenant or object id)'
        }
    }

    Context 'the real Resolve-PostureOverride' {
        It 'an override of the vault lowers the finding to info, and the applied override is in the artifact and valid under the real schema' {
            $vault = Get-TestVault -Name 'rsv-lone'
            Register-RealVault -Vault $vault
            $override = @{ checkId = 'restore-readiness.cross-region'; vaultId = $vault.id; reason = 'accepted until the vault is replaced'; approvedBy = 'owner'; approvedAtUtc = (Get-RealInstant -Days -1); expiresUtc = (Get-RealInstant -Days 30) }
            $context = New-RealContext
            $result = Invoke-Module -Context $context -Options @{ overrides = @($override) }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            $found = @(Get-Finding -Result $result -Check 'cross-region')
            $found.Count | Should -Be 1
            $found[0].severity | Should -BeExactly 'info'
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
            $artifact = ConvertFrom-Json -InputObject $artifactText
            @($artifact.overrides).Count | Should -Be 1
            $artifact.overrides[0].checkId | Should -BeExactly 'restore-readiness.cross-region'
            $artifact.overrides[0].vaultId | Should -BeExactly $vault.id
            $artifact.overrides[0].lowered | Should -Be 1
        }

        It 'an override of a vault that the findings do not name lowers nothing and is in neither list' {
            $vault = Get-TestVault -Name 'rsv-lone'
            Register-RealVault -Vault $vault
            $other = New-PostureTestResourceId -Kind rsv -Name 'rsv-another' -Subscription $script:Sub['vault']
            $override = @{ checkId = 'restore-readiness.cross-region'; vaultId = $other; reason = 'accepted until the vault is replaced'; approvedBy = 'owner'; approvedAtUtc = (Get-RealInstant -Days -1); expiresUtc = (Get-RealInstant -Days 30) }
            $context = New-RealContext
            $result = Invoke-Module -Context $context -Options @{ overrides = @($override) }
            @(Get-Finding -Result $result -Check 'cross-region')[0].severity | Should -BeExactly 'high'
            @((ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw)).overrides).Count | Should -Be 0
        }

        It 'a rejected override adds the finding override-invalid (medium, posture) that the module keeps after its own, and the artifact stays valid' {
            Register-RealVault -Vault (Get-TestVault -Name 'rsv-lone')
            $override = @{ checkId = 'restore-readiness.cross-region'; vaultId = 'rsv-lone'; reason = 'accepted until the vault is replaced'; approvedBy = 'owner'; approvedAtUtc = (Get-RealInstant -Days -1); expiresUtc = (Get-RealInstant -Days 30) }
            $context = New-RealContext
            $result = Invoke-Module -Context $context -Options @{ overrides = @($override) }
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1 }
            (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'restore-readiness.cross-region,override-invalid'
            @(Get-Finding -Result $result -Check 'cross-region')[0].severity | Should -BeExactly 'high'
            $invalid = @($result.findings | Where-Object { $_.id -ceq 'override-invalid' })[0]
            $invalid.severity | Should -BeExactly 'medium'
            $invalid.category | Should -BeExactly 'posture'
            $artifactText = Get-Content -LiteralPath (Join-Path $context.ArtifactsDir 'posture' 'restore-readiness.json') -Raw
            (Test-Json -Json $artifactText -Schema $script:ArtifactSchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaError) | Should -BeTrue -Because ((@($schemaError) | ForEach-Object { $_.Exception.Message }) -join '; ')
        }
    }
}
