---
title: Evidence and verification
description: How Forge turns a drill's results into a signed, anchored evidence bundle that you can check offline. In development; live validation hasn't run.
sidebar:
  order: 5
  badge:
    text: In development
    variant: caution
---

:::caution[Public release boundary]
The evidence libraries and the ten stage modules that write, seal and check a drill's evidence are in the public tree, in `src/scripts/dr-pipeline`, built and tested offline against fixtures. The evidence pack script and the stand-alone verifier are in the public tree too, built and tested offline against fixtures and doubles of the Azure seams. The Bicep template for the export isn't in the public tree yet, and the chain's end-to-end live validation hasn't run: no live drill has produced a real export, signature, or ledger entry yet. A bundle records what a drill produced. It doesn't turn a drill that used a mock stage into a recovery proof.
:::

A drill's result counts as proof when someone who doesn't trust the people who ran it can check it. The evidence chain has that goal. It's designed to turn a drill's results into one bundle, keep a copy in storage that has a retention policy, sign the bundle's hash, anchor the hash in a ledger, and let you check each part offline.

## The chain

| Step | What it's designed to do | Azure service | Status |
| --- | --- | --- | --- |
| Bundle | Write the drill's stage results, measurements, score, and listed artifacts as one bundle. Its description is canonical JSON, each file has a SHA-256 hash, and the bundle hash covers the exact bytes of that description. The bundle holds no raw backup content, token, or connection string, and a content check refuses one that does. | None | In development |
| Export | Copy the Forge result table to a storage account that is separate from the twin, so that deleting the twin doesn't delete the evidence. A [Log Analytics data export rule](https://learn.microsoft.com/azure/azure-monitor/logs/logs-data-export) does the copy. Forge deploys the rule and the account from a Bicep template that you preview before you apply it, and it checks that exports are arriving. | Log Analytics, Azure Blob Storage | In development |
| Publish | Publish the bundle to a container with a time-based retention policy, one blob at a time. Each blob is written once, read back, and hashed. A blob that already exists with different content is a finding, and Forge never overwrites it. Access uses Microsoft Entra ID sign-in. The template turns off shared-key access, and Forge never accepts a storage key, a shared access signature (SAS) token, or a connection string. | Azure Blob Storage | In development |
| Sign | Have Azure Key Vault sign the bundle's hash with an ES256 key, and store the signature beside the bundle. Signing is refused unless a verified export exists. cosign and an external attestation are optional add-ons. | Azure Key Vault | In development |
| Anchor | Write one entry per drill to Azure Confidential Ledger that holds the bundle hash, and store the receipt with the bundle. A second run of the same drill writes nothing. | Azure Confidential Ledger | In development |
| Map | Map categories of evidence to control identifiers that Microsoft publishes. Each mapping carries a review status. | Azure Policy, Microsoft Purview | In development |
| Report | Render an auditor report with scope, recovery targets against measured results, evidence, findings, and sign-off. The report renders recorded evidence and doesn't evaluate the seal. Optional OSCAL (Open Security Controls Assessment Language), CloudEvents, and OpenTelemetry outputs carry the same facts in open formats. | None | In development |
| Verify | Support offline checks of the file hashes, the signature against the public key that should have signed the bundle, and the ledger receipt against the identity certificate of the ledger. The Forge modules can also pin that key by its SHA-256 thumbprint. A thumbprint names a key, so it can't verify a signature by itself. | None | In development. The stand-alone verifier, `Test-EvidenceBundleStandalone.ps1`, takes that public key and that certificate. It's in the public tree, built and tested offline and not yet validated live, and it hasn't checked a receipt from a real ledger. |

The chain needs a Log Analytics workspace that holds the result table, a Key Vault key for signing, and an existing Confidential Ledger for anchoring. A module reports `unavailable` with a reason when a prerequisite is missing, and a missing export blocks every signature.

## What each word means

| Word | What backs it in the design | What it doesn't mean |
| --- | --- | --- |
| Signed | An ES256 signature over the bundle hash. The private key stays in Key Vault, and the signing identity is limited to reading the public part of one pinned key version and signing with it. | That the recovery was good. A signature shows that the results haven't changed since signing, and nothing more. |
| Anchored | A ledger entry that holds the bundle hash, with a receipt that verifies offline. | That the contents are true. It shows that this exact bundle existed when the entry was written. |
| Retained | Blobs in [immutable storage with a time-based retention policy](https://learn.microsoft.com/azure/storage/blobs/immutable-storage-overview). The default period is 365 days, which is a Forge default and not a regulatory period. Forge creates the policy unlocked and never locks it. | Legal immutability. Until the storage owner locks the policy by hand, don't call the evidence immutable, and don't use it as a compliance claim. |
| Mapped | A control identifier listed next to a category of evidence. | That a framework has been attained. A mapping supports review. It doesn't state compliance. |

## What hasn't run, and what isn't covered

- **Live validation.** The chain has been tested offline. A bounded live run with a real export, a real signature, and an entry in a disposable ledger hasn't happened yet.
- **Automatic packs.** A drill doesn't create an evidence pack by itself. An operator runs the pack after a drill with `Invoke-EvidencePack.ps1`, which is in the public tree, built and tested offline against doubles of the Azure seams.
- **The stand-alone verifier hasn't met a real ledger.** The offline check can use Forge's own PowerShell modules or `Test-EvidenceBundleStandalone.ps1`, a single script that uses no Forge code, so that an auditor doesn't have to trust Forge to check Forge. The script takes the public key that should have signed the bundle and the identity certificate of the ledger. A check that it can't make, such as the signature when you give it no key, ends as not-checked, which is never a pass. The script is in the public tree, built and tested offline over bundles that the tests build, sign with an in-memory key and anchor in an in-memory ledger. It hasn't checked a receipt from a real ledger.
- **Portal and MCP views of a bundle.** The control plane doesn't read bundles yet. `dr_run_evidence` returns what a drill recorded, and its evidence-bundle pointer is empty because no evidence index exists. See [Interfaces](/azure-resilience-forge/architecture/reference/interfaces/#validation-tools).
- **Control mappings.** The catalog names its Microsoft sources and holds few control mappings. A framework with no Microsoft source is labelled so.
- **Compliance.** Forge doesn't certify anything, and it doesn't state that a framework has been attained.

## Related

- [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/)
- [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/)
- [Microsoft tool matrix](/azure-resilience-forge/architecture/platform/microsoft-tool-matrix/)
- [Control plane](/azure-resilience-forge/architecture/platform/control-plane/)
- [Identity and trust boundaries](/azure-resilience-forge/architecture/foundation/identity-and-trust/)
