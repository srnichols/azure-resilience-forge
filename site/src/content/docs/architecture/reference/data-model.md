---
title: Data model
description: Preview domain entities, relationships, partitioning, and lifecycle states used by the Forge control plane.
sidebar:
  order: 2
  badge:
    text: In development
    variant: caution
---

The Forge control plane uses a customer-scoped domain model for Forge Cells, validation operations, recovery manifests, plug-in instances, clean-room recovery sessions, and capability catalog records.

:::caution[Preview]
The data model is in development. The model types exist in the repository, but persistence wiring, schemas, and field names may change before the first release.
:::

## Storage shape

The preview design groups control-plane state into logical containers. Customer-scoped records use `customerId` so dashboards, validation history, manifests, and recoveries can be queried for one customer at a time. Cell-scoped records use `cellId` where high-frequency updates are tied to a specific Forge Cell.

| Container | Partition key | Primary entity | Scope |
| --- | --- | --- | --- |
| `customers` | `/customerId` | Customer | Customer root record. |
| `cells` | `/cellId` | Cell | Forge Cell and Recovery Twin inventory. |
| `operations` | `/customerId` | Operation | Validation drills and long-running operations. |
| `manifests` | `/customerId` | Manifest | Recovery and validation manifests. |
| `plugins` | `/cellId` | PluginInstance | Plug-in instances running in a Forge Cell sandbox. |
| `recoveries` | `/customerId` | CleanRoomSession | Clean-room recovery sessions and attestations. |
| `catalogs` | `/type` | ForgeAgent, CapabilityPartner, CapabilityModule | Typed catalog records. |

The model uses opaque identifiers such as `customerId`, `cellId`, and operation IDs. Do not encode people, tenant IDs, subscriptions, or environment names in identifiers.

## Core entities

### Customer

A customer record is the tenant root for Forge control-plane operations. Other customer-scoped entities reference it by `customerId`.

| Field | Type | Notes |
| --- | --- | --- |
| `id` / `customerId` | string | Opaque identifier and partition key. |
| `name` | string | Display name. Use sample names such as Contoso in documentation. |
| `tier` | enum | `Bronze`, `Silver`, or `Gold` classification. |
| `dataResidency` | string | Region grouping used by deployment and policy logic. |
| `deploymentModel` | string | Deployment model label. |
| `createdAt` | datetime | UTC creation timestamp. |
| `onboardedAt` | datetime? | Set when onboarding completes. |

### Cell

A cell record represents an isolated Forge Cell used for validation, recovery, forensics, or analytics workflows.

| Field | Type | Notes |
| --- | --- | --- |
| `id` / `cellId` | string | Opaque identifier and partition key. |
| `customerId` | string | Owning customer. |
| `region` | string | Azure region for the cell. |
| `type` | enum | `RecoveryTwinPersistent`, `RecoveryTwinEphemeral`, `ValidationTwin`, `Forensic`, or `Analytics`. |
| `status` | enum | `Provisioning`, `Active`, `Degraded`, `Failed`, `Decommissioning`, or `Decommissioned`. |
| `size` | string | Size profile such as standard or compute optimized. |
| `pairedCellId` | string? | Optional cross-region pair. |
| `pairedRegion` | string? | Optional paired Azure region. |
| `providerName` | string? | Vendor-neutral plug-in provider slug. In code, this may still appear as a legacy field name. |
| `createdAt` | datetime | UTC creation timestamp. |
| `lastHealthCheck` | datetime? | Last health assessment time. |
| `healthScore` | object? | Infrastructure, plug-in, network, data, and assessed timestamp. |

### Operation

An operation tracks validation drills, scheduled validations, and cell lifecycle work.

| Field | Type | Notes |
| --- | --- | --- |
| `id` | string | Opaque operation identifier. |
| `customerId` | string | Partition key and tenant boundary. |
| `cellId` | string | Target Forge Cell. |
| `operationType` | string | Operation category, such as validation or lifecycle work. |
| `status` | enum | `Pending`, `InProgress`, `Succeeded`, `Failed`, or `Cancelled`. |
| `startedAt` | datetime | UTC start time. |
| `completedAt` | datetime? | Set for terminal states. |
| `durationMs` | number? | Duration after completion. |
| `errorMessage` | string? | Failure details when status is `Failed`. |
| `confidenceResult` | object? | Recovery confidence score, measured RTO/RPO, application counts, findings, and assessment time. |

### Manifest

A manifest describes the target recovery or validation scope. It may include the manifest body and metadata about validation and publication.

| Field | Type | Notes |
| --- | --- | --- |
| `id` | string | Opaque manifest identifier. |
| `customerId` | string | Partition key. |
| `name` | string | Human-readable manifest name. |
| `version` | string | Version label. |
| `templateType` | string | Pattern such as persistent Recovery Twin, ephemeral Recovery Twin, forensic, or custom. |
| `yamlContent` | string? | Manifest content when stored inline. |
| `isValid` | bool | Last validation result. |
| `validationError` | string? | Validation message when invalid. |
| `createdAt` | datetime | UTC creation timestamp. |
| `lastValidatedAt` | datetime? | Last validation time. |
| `isSealed` | bool | Indicates whether publication metadata has been set. |
| `sealedAt`, `sealedContentHash`, `signature`, `signatureAlgorithm`, `signatureKeyId`, `sealUri` | optional | Publication and evidence metadata. |

### Plug-in instance

A plug-in instance represents a sandboxed integration component attached to a Forge Cell.

| Field | Type | Notes |
| --- | --- | --- |
| `id` | string | Opaque plug-in instance identifier. |
| `cellId` | string | Partition key and hosting Forge Cell. |
| `providerName` | string | Vendor-neutral provider slug. In code, this may still appear as a legacy field name. |
| `stage` | enum | `Ingest`, `Scan`, `Forensics`, `Validate`, or `Recover`. |
| `status` | string | Health or runtime status such as healthy, degraded, failed, or restarting. |
| `containerAppId` | string? | Optional Azure Container Apps resource reference. |
| `consecutiveFailures` | number | Heartbeat failure counter. |
| `lastHeartbeat` | datetime? | Last heartbeat time. |
| `deployedAt` | datetime | UTC deployment timestamp. |

### Clean-room recovery session

A clean-room recovery session tracks an isolated activation and its attestation.

| Field | Type | Notes |
| --- | --- | --- |
| `id` | string | Opaque recovery session identifier. |
| `customerId` | string | Partition key. |
| `cellId` | string | Target Forge Cell. |
| `status` | string | Activation and attestation lifecycle state. |
| `activationReason` | string | Drill or incident reason. Do not put confidential details in this field. |
| `activatedAt` | datetime | UTC activation timestamp. |
| `completedAt` | datetime? | Set when the session closes. |
| `attestationToken` | string? | Integrity proof after attestation. |
| `shadowIdentityProvisioned` | bool | Indicates whether isolated identity setup completed. |

### Catalog records

The catalog container uses a `type` discriminator so multiple record kinds can share one container.

| Type | Entity | Key fields |
| --- | --- | --- |
| `agent` | ForgeAgent | `slug`, `name`, `type`, `status`, `schedule`, `lastRunAt`, `allowedTools`, rate and data-classification settings. |
| `partner` | CapabilityPartner | `id`, `name`, `tier`, `status`, `registeredAt`, optional notes, and optional brand metadata. This represents a plug-in publisher record, not a partnership claim. |
| `module` | CapabilityModule | `id`, `partnerId`, `name`, `version`, `kind`, `reviewStatus`, `attachmentPoints`, optional Azure Verified Module reference, submitted and reviewed timestamps. |

## Relationships

Forge treats datastore relationships as logical references that services enforce.

| Relationship | Description |
| --- | --- |
| Customer to cells | One customer can own many Forge Cells. Cells partition by `cellId`, so customer cell lists can require a cross-partition query. |
| Customer to operations | One customer can have many operations. Operation history is customer-partitioned. |
| Customer to manifests | One customer can have many manifests. Manifest queries stay within the customer partition. |
| Customer to recoveries | One customer can have many clean-room recovery sessions. |
| Cell to plug-ins | One Forge Cell can host many plug-in instances. Plug-in health stays within the cell partition. |
| Cell to operations and recoveries | Operations and recoveries reference the target cell while remaining customer-partitioned. |
| Catalog records | Catalog records are grouped by `type` and referenced by tools and services as needed. |

## Lifecycle states

| Entity | States |
| --- | --- |
| Cell | `Provisioning` -> `Active` -> `Degraded` or `Failed` when unhealthy -> `Decommissioning` -> `Decommissioned`. |
| Operation | `Pending` -> `InProgress` -> `Succeeded`, `Failed`, or `Cancelled`. |
| Plug-in instance | Status strings currently include healthy, degraded, failed, and restarting. |
| Clean-room recovery | Status strings track activation, active work, attestation, completion, and failure. |
| Capability module | `submitted` -> `in-review` -> `approved` or `rejected`. |
| Capability publisher | `active` or `suspended`. |
| Forge agent | `Enabled`, `Disabled`, or `KillSwitched`. |

## Partitioning and tenant isolation

The hot path is customer-scoped. Services should attach a `customerId` predicate to every customer-scoped read and write. Cell-scoped containers isolate high-frequency health and heartbeat records by `cellId`.

This model intentionally avoids cross-container joins. Application services compose records across containers after they have enforced customer scope. Use parameterized queries and avoid storing secrets, tokens, real customer names, tenant IDs, or subscription IDs in documents.

## Related

- [Interfaces](/azure-resilience-forge/architecture/reference/interfaces/)
- [Forge Cell lifecycle](/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/)
- [Plug-in pipeline](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
- [Manifest schema](/azure-resilience-forge/manual/reference/manifest-schema/)
