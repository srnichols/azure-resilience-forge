---
title: Clean-room recovery
description: Select a clean restore point, activate an isolated Recovery Twin, and attest recovered workloads.
sidebar:
  order: 2
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

Clean-room recovery is the process of restoring a workload into an isolated Recovery Twin before you trust it. The goal is to choose a clean restore point, recover into a hardened cell, scan and validate the result, and preserve evidence for your incident record.

The workflow is **in development**. Playbooks and orchestration contracts exist, but end-to-end recovery with real backup platforms hasn't been validated for release.

In plain terms: a clean room is the real-incident version of a drill. A drill is practice, and nothing goes back to production. In a clean room, a person confirms that the restored copy is clean and approves it, and only then does a clean copy go back to production.

![Two lanes of steps. A drill restores, scans, tests, scores and keeps the evidence, then cleans up the cell. A clean room restores, scans, confirms the copy is clean, has a person decide, and only then promotes a clean copy to production.](../../../../assets/diagrams/drill-vs-incident-1.svg)

_Figure: A drill is practice. A clean room is the real thing._

## Recovery flow

| Step | Purpose | Output |
| --- | --- | --- |
| Select restore point | Find a restore point before the earliest known compromise | Recommended restore point and confidence |
| Approve activation | Require human confirmation before recovery starts | Approved request with verifier and incident ID |
| Activate clean room | Deploy or configure a hardened Recovery Twin | Isolated cell and audit record |
| Mount backup | Attach approved restore data | Mounted data or workload images |
| Validate recovery | Run threat, network, identity, and posture checks | Attestation score and findings |
| Preserve evidence | Store the report in immutable storage and record a base64-encoded copy of it; signing and a cryptographic hash are planned | Chain-of-custody record |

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

## Select a restore point

1. Review backup catalog history for the affected workload.
2. Identify the earliest known compromise time from security telemetry.
3. Keep only restore points before that time.
4. Prefer restore points with recent clean scans and complete workload coverage.
5. Record the reason for the selected restore point.

:::note
Preview clean-point scoring is a decision aid. Your incident response team remains responsible for approving or overriding the recommendation.
:::

## Activate the clean room

1. Confirm the restore point and incident ID.
2. Confirm the target region and resource group naming.
3. Require human approval before provisioning.
4. Enable stricter network isolation for the clean-room profile.
5. Enable full audit logging to `AcfrCleanRoomAudit_CL`.
6. Use managed identity for playbooks, storage, Key Vault, and Log Analytics access.
7. Mount the approved restore point.

## Validate before promotion

Run checks before you consider the recovered workload safe:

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
