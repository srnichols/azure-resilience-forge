---
title: Clean-room recovery
description: Select a clean restore point, activate an isolated Recovery Twin, and attest recovered workloads.
sidebar:
  order: 2
  badge:
    text: In development
    variant: caution
---

:::caution[Public release boundary]
Clean-room templates, playbooks, and orchestration contracts are implemented in project source and pending public import. This public preview shows design and sample portal states; it cannot run the complete clean-room recovery flow.
:::

Clean-room recovery is the target process for restoring a workload into an isolated Recovery Twin before you trust it. The target flow chooses a clean restore point, recovers into a hardened cell, scans and validates the result, and preserves evidence for your incident record.

The project-source workflow is **in development** and has not completed end-to-end recovery with real backup platforms. Its implementation is pending public import, and the public preview provides no live recovery result.

In plain terms: a target clean room is the real-incident version of a drill. A drill is practice, and nothing goes back to production. In the target clean room, an operator confirms that the restored copy is clean and approves it before a clean copy goes back to production.

![TARGET ARCHITECTURE / NOT LIVE PROOF: planned drill and clean-room lanes for restore, scan, evidence, approval, cleanup, and production promotion](../../../../assets/diagrams/drill-vs-incident-1.svg)

_Figure: Target drill and clean-room flows. They are in development, use sample data in the portal, and aren't live recovery proof._

## Target recovery flow

| Step | Target purpose | Target output |
| --- | --- | --- |
| Select restore point | Find a restore point before the earliest known compromise | Recommended restore point and confidence |
| Approve activation | Require human confirmation before recovery starts | Approved request with verifier and incident ID |
| Activate clean room | Deploy or configure a hardened Recovery Twin | Isolated cell and audit record |
| Mount backup | Attach approved restore data | Mounted data or workload images |
| Validate recovery | Run threat, network, identity, and posture checks | Attestation score and findings |
| Preserve evidence | Store the report in immutable storage and record a base64-encoded copy of it; signing and a cryptographic hash are planned | Chain-of-custody record |

![PROJECT SOURCE: a Forge Cell and mock-backed lifecycle implemented upstream and pending public import. PUBLIC PREVIEW: no complete clean-room execution. TARGET: operator-approved real restore, measured RTO/RPO, Sentinel publication, retained proof, and automatic cleanup.](../../../../assets/diagrams/recovery-twin-ephemeral-1.svg)

_Figure: The complete clean-room lifecycle is a target. The pending project-source path uses mock stages 2 to 5 and operator-run cleanup; retained backup and evidence costs remain._

## Inputs to gather

| Input | Example |
| --- | --- |
| Incident ID | `INC-000000` |
| Subscription ID | `00000000-0000-0000-0000-000000000000` |
| Target region | `eastus2` |
| Source resource group | `rg-forge-dev-eastus2` |
| Candidate restore point | `2026-10-01T10:00:00Z` |
| Approver | `operator@contoso.com` |
| Verification method | `pim-mfa` or `out-of-band` |

Use out-of-band verification if you have reason to distrust the identity system involved in normal approval.

## Target: select a restore point

An operator performs these target steps after the recovery path is available in the public release:

1. Review backup catalog history for the affected workload.
2. Identify the earliest known compromise time from security telemetry.
3. Keep only restore points before that time.
4. Prefer restore points with recent clean scans and complete workload coverage.
5. Record the reason for the selected restore point.

:::note
Preview clean-point scoring is a decision aid. Your incident response team remains responsible for approving or overriding the recommendation.
:::

## Target: activate the clean room

1. Confirm the restore point and incident ID.
2. Confirm the target region and resource group naming.
3. Require human approval before provisioning.
4. Enable stricter network isolation for the clean-room profile.
5. Enable full audit logging to `AcfrCleanRoomAudit_CL`.
6. Use managed identity for playbooks, storage, Key Vault, and Log Analytics access.
7. Mount the approved restore point.

## Validate before promotion

This is a target, operator-run gate. Run checks before you consider the recovered workload safe:

| Check | What it proves |
| --- | --- |
| Defender scan | No active threat signal in recovered resources |
| Indicator query | Restored data doesn't match known indicators |
| Network flow review | No unexpected outbound or lateral paths |
| Identity audit | No rogue accounts or unexpected elevation |
| Posture score | Recovered workload meets your minimum security baseline |

If any check fails, keep the environment isolated, document the failure, and choose a different restore point or remediate inside the clean room.

## Evidence

Preserve:

- Restore point selection rationale.
- Approval and verification method.
- Recovery operation timestamps.
- Validation checks and pass/fail results.
- A base64-encoded copy of the attestation report (a cryptographic hash is planned).
- Any manual override reason.

## Follow a session in the portal

During an incident, the portal shows which Forge Cells are affected and tracks each clean-room session.

![The dashboard during an active ransomware incident, with a failed Forge Cell in the health chart and a failed-state alert under Recent Alerts](../../../../assets/screenshots/portal-ransomware-dashboard.png)

_Figure: The dashboard during an incident, using the Ransomware sample scenario._

Open **Clean Room** to see every session with its Forge Cell, reason, status, and attestation. Select a session to see its details, including the activation reason, Shadow Identity state, and attestation status.

![The Clean Room Sessions page with three incident sessions in different states and the details panel open for the active session](../../../../assets/screenshots/portal-cleanroom-detail.png)

_Figure: Clean-room sessions, with the details panel open._

A non-demo control-plane request starts in `activating`. A configured recovery provider must supply the measured transition to `active`, the identity checks, and attestation evidence before promotion can proceed; otherwise the provider-dependent operations refuse to invent a result. This preview does not complete those provider transitions. Demo scenarios display sample `active`, `attesting`, and `completed` or `failed` states, and attestation stays **Pending** until the checks in [Validate before promotion](#validate-before-promotion) pass.

## Related

- [Forensic investigation](/azure-resilience-forge/manual/recovery/forensic-investigation/)
- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
- [Clean-room recovery architecture](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/)
- [Sentinel content](/azure-resilience-forge/manual/reference/sentinel-content/)
