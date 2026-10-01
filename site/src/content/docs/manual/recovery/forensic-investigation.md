---
title: Forensic investigation
description: Investigate compromised backups in an isolated Forensic Twin with read-only mounts and evidence logging.
sidebar:
  order: 3
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

A Forensic Twin is an isolated investigation environment for examining backup snapshots without contaminating production or the recovery environment. It is designed for your incident response team, security operations analysts, and evidence reviewers.

The current workflow is **in development**. Templates and Microsoft Sentinel content exist, but the full forensic procedure hasn't been validated for release.

## When to use a Forensic Twin

Use a Forensic Twin when you need to:

- Examine suspicious backup snapshots without restoring them into production.
- Hunt for indicators of compromise in recovered data.
- Build an evidence package with chain-of-custody records.
- Validate whether a restore point is suitable for clean-room recovery.
- Keep investigation tooling separate from Recovery Twins and Validation Twins.

## Security model

| Control | Expected behavior |
| --- | --- |
| Read-only mounts | Backup data is mounted without write permission |
| Zero egress | No outbound internet or production network path |
| Confidential compute | Confidential VM options can protect investigation integrity |
| Immutable evidence | Evidence packages are sealed in WORM-capable storage |
| Audit logging | Analyst actions are logged to `AcfrForensicAudit_CL` |
| TTL | The forensic environment is ephemeral and expires |

## Investigation workflow

1. Open an investigation record and assign an investigation ID.
2. Select the backup snapshot or restore point to examine.
3. Provision the Forensic Twin with read-only data mounts.
4. Confirm zero-egress network rules before analysts start.
5. Run threat-hunting queries and file-hash correlation.
6. Export only approved evidence packages.
7. Seal evidence with a hash and store it in immutable storage.
8. Destroy the Forensic Twin when the investigation window ends.

## Data to record

| Field | Example |
| --- | --- |
| Investigation ID | `INV-000001` |
| Cell ID | `forensic-contoso-eastus2-001` |
| Analyst | `analyst@contoso.com` |
| Action | `mount-backup`, `run-query`, `export-evidence`, `generate-report`, `unmount` |
| Backup reference | Redacted snapshot reference |
| Result count | Number of query results |
| Evidence package ID | `evidence-000001` |
| Chain-of-custody hash | SHA-256 hash |

Don't include raw secrets, personal data, tenant IDs, or full customer identifiers in exported evidence unless your investigation policy explicitly requires it.

## Threat-hunting content

The Sentinel content includes forensic-oriented rules and workbooks for:

- Indicator correlation against backup hashes.
- Write attempts against read-only forensic mounts.
- Ransomware indicators.
- Identity compromise indicators.
- Credential exposure.
- Attack timeline reconstruction.
- Evidence summary views.

## Handling failures

| Failure | Action |
| --- | --- |
| Analyst write attempt | Block, log, and review chain-of-custody impact |
| Egress attempt | Block, log, and inspect the source process |
| TTL near expiry | Extend only through an approved change or export evidence and teardown |
| Evidence package too large | Chunk the package and link chunks in a manifest |
| Malware executes | Keep the cell isolated and preserve logs before teardown |

## Related

- [Clean-room recovery](/azure-resilience-forge/manual/recovery/clean-room-recovery/)
- [Network isolation](/azure-resilience-forge/architecture/patterns/network-isolation/)
- [Recovery Twin ephemeral pattern](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/)
- [Sentinel content](/azure-resilience-forge/manual/reference/sentinel-content/)
