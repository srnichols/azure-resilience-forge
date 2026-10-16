namespace Forge.ControlPlane.Branding;

/// <summary>
/// Canonical glossary — one-line definitions for every Forge term used in tooltips and help.
/// Keep entries to 1–2 sentences. Single source of truth shared by portal and Help drawer.
/// </summary>
public static class ForgeGlossary
{
    // Customer & tenancy
    public const string Customer =
        "A tenant protected by the Forge platform. Each customer has isolated CELLs, manifests, and recovery history.";
    public const string RecoveryTier =
        "SLA tier (Bronze/Silver/Gold) that determines RTO, RPO, and which CELL types a customer receives.";

    // CELL basics
    public const string Cell =
        "A CELL (Customer Environment Landing & Lifecycle) is an isolated recovery environment for a single customer.";
    public const string RecoveryTwinEphemeral =
        "On-demand recovery environment built at failover time and destroyed after the incident.";
    public const string RecoveryTwinPersistent =
        "Pre-staged recovery environment that stays deallocated until an incident activates it.";
    public const string ValidationTwin =
        "Proactive DR validation environment — always ephemeral — used to prove recovery works on a schedule.";
    public const string ForensicCell =
        "Isolated environment for post-breach forensics and ransomware simulations with chain-of-custody controls.";

    // Health & metrics
    public const string DrConfidence =
        "Composite score (0–100%) combining RTO achievement, RPO achievement, app coverage, and plugin health from the last validation.";
    public const string CellHealth =
        "Weighted average of infrastructure, plugin, network, and data health signals. ≥80 healthy, 50–79 degraded, <50 failed.";
    public const string PluginStage =
        "Which phase of the recovery pipeline a plugin participates in: Ingest, Scan, Recover, Attest, or Decommission.";

    // Operations
    public const string Operation =
        "Any tracked action on a CELL — DR validation, provisioning, plugin restart, failover, or clean room activation.";
    public const string CleanRoom =
        "Isolated recovery session with shadow identity, network isolation, and 4-check attestation before workloads come online.";
    public const string Attestation =
        "Cryptographic proof that a recovered environment passed all 4 checks: identity, network, data integrity, and audit trail.";

    // Manifest
    public const string Manifest =
        "A BCDR Manifest is the declarative contract describing what to recover, from where, and which partner modules to use.";
    public const string RecoveryKitTemplate =
        "Pre-built manifest template (Basic, Enterprise DR, Forensic) that can be cloned and customized per customer.";

    // Plugins
    public const string Plugin =
        "Partner capability (e.g., Litware, Tailspin) registered to a CELL stage. Monitored for heartbeats and consecutive failures.";
    public const string PluginHealthy = "Heartbeat within SLA and no consecutive failures.";
    public const string PluginDegraded = "≥3 consecutive failures — restart may be auto-triggered.";
    public const string PluginFailed = "≥5 consecutive failures — human intervention required.";
}
