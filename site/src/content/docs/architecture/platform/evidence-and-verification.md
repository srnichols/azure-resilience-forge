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
The evidence chain is implemented in project source and tested offline against fixtures and recorded API answers. It's pending public import, and its end-to-end live validation hasn't run: no live drill has produced a real export, signature, or ledger entry yet. A bundle records what a drill produced. It doesn't turn a drill that used a mock stage into a recovery proof.
:::

A drill's result counts as proof when someone who doesn't trust the people who ran it can check it. The evidence chain is designed for that. It turns a drill's results into one bundle, keeps a copy in storage that has a retention policy, signs the bundle's hash, anchors the hash in a ledger, and lets you check each part offline.

## The chain

| Step | What happens | Azure service | Status |
| --- | --- | --- | --- |
| Bundle | The drill's stage results, measurements, score, and listed artifacts are written as one bundle. Its description is canonical JSON, each file has a SHA-256 hash, and the bundle hash covers the exact bytes of that description. The bundle holds no raw backup content, token, or connection string, and a content check refuses one that does. | None | In development |
| Export | A [Log Analytics data export rule](https://learn.microsoft.com/azure/azure-monitor/logs/logs-data-export) copies the Forge result table to a storage account that is separate from the twin, so deleting the twin doesn't delete the evidence. Forge deploys the rule and the account from a Bicep template that you preview before you apply it, and it checks that exports are arriving. | Log Analytics, Azure Blob Storage | In development |
| Publish | The bundle is published to a container with a time-based retention policy, one blob at a time. Each blob is written once, read back, and hashed. A blob that already exists with different content is a finding, and Forge never overwrites it. Access uses Microsoft Entra ID sign-in. The template turns off shared-key access, and Forge never accepts a storage key, a SAS token, or a connection string. | Azure Blob Storage | In development |
| Sign | Azure Key Vault signs the bundle's hash with an ES256 key, and the signature is stored beside the bundle. Signing is refused unless a verified export exists. cosign and an external attestation are optional add-ons. | Azure Key Vault | In development |
| Anchor | One entry per drill in Azure Confidential Ledger holds the bundle hash. The receipt is stored with the bundle and checked offline. A second run of the same drill writes nothing. | Azure Confidential Ledger | In development |
| Map | Categories of evidence are mapped to control identifiers that Microsoft publishes, and each mapping carries a review status. | Microsoft Defender for Cloud, Azure Policy, Microsoft Purview | In development |
| Report | An auditor report shows scope, recovery targets against measured results, evidence, findings, and sign-off. Optional OSCAL, CloudEvents, and OpenTelemetry outputs carry the same facts in open formats. | None | In development |
| Verify | You check the file hashes, the signature against a key thumbprint that you pin, and the ledger receipt against the ledger's service certificate. All of it runs offline. | None | In development. A stand-alone verifier is Planned. |

The chain needs a Log Analytics workspace that holds the result table, a Key Vault key for signing, and an existing Confidential Ledger for anchoring. A module reports `unavailable` with a reason when a prerequisite is missing, and a missing export blocks every signature.

## What each word means

| Word | What backs it | What it doesn't mean |
| --- | --- | --- |
| Signed | An ES256 signature covers the bundle hash. The private key stays in Key Vault. The signing identity can read the public part of one pinned key version and sign with it, and nothing else. | That the recovery was good. A signature shows that the results haven't changed since signing, and nothing more. |
| Anchored | A ledger entry holds the bundle hash, and its receipt verifies offline. | That the contents are true. It shows that this exact bundle existed when the entry was written. |
| Retained | The blobs sit in [immutable storage with a time-based retention policy](https://learn.microsoft.com/azure/storage/blobs/immutable-storage-overview). The default period is 365 days, which is a Forge default and not a regulatory period. Forge creates the policy unlocked and never locks it. | Legal immutability. Until the storage owner locks the policy by hand, don't call the evidence immutable, and don't use it as a compliance claim. |
| Mapped | A control identifier is listed next to a category of evidence. | That a framework has been attained. A mapping supports review. It doesn't state compliance. |

## What hasn't run, and what isn't covered

- **Live validation.** The chain has been tested offline. A bounded live run with a real export, a real signature, and an entry in a disposable ledger hasn't happened yet.
- **Automatic packs.** A scheduled drill doesn't create an evidence pack. An operator runs the pack after a drill.
- **A stand-alone verifier.** Today the offline check uses Forge's own PowerShell modules. A single script that uses no Forge code, so that an auditor doesn't have to trust Forge to check Forge, is planned.
- **Portal and MCP views of a bundle.** The control plane doesn't read bundles yet. `dr_run_evidence` returns what a drill recorded, and its evidence-bundle pointer is empty because no evidence index exists. See [Interfaces](/azure-resilience-forge/architecture/reference/interfaces/#validation-tools).
- **Control mappings.** The catalog names its Microsoft sources and holds few control mappings. A framework with no Microsoft source is labelled so.
- **Compliance.** Forge doesn't certify anything, and it doesn't state that a framework has been attained.

## Related

- [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/)
- [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/)
- [Microsoft tool matrix](/azure-resilience-forge/architecture/platform/microsoft-tool-matrix/)
- [Control plane](/azure-resilience-forge/architecture/platform/control-plane/)
- [Identity and trust boundaries](/azure-resilience-forge/architecture/foundation/identity-and-trust/)
