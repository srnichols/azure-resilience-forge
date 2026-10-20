using System.Collections.Frozen;

namespace Forge.ControlPlane.Branding;

/// <summary>
/// Per-route help content shown in the Help drawer. Each entry has a short
/// "what is this page for" blurb and an optional deep link into the
/// external architecture manual. Keep blurbs to 2–3 sentences.
/// </summary>
public static class HelpContent
{
    /// <summary>Base URL of the external Forge architecture manual.</summary>
    public const string ManualBaseUrl = "https://the-forge-manual.azureedge.net";

    /// <summary>A piece of help content for a single route.</summary>
    public sealed record HelpEntry(string Title, string Blurb, string? ManualPath);

    private static readonly FrozenDictionary<string, HelpEntry> _routes = new Dictionary<string, HelpEntry>
    {
        ["/"] = new(
            "Operations Dashboard",
            "Live overview of every customer, CELL, and active alert. Use the metric cards to spot fleet-wide trends and the health donut to find degraded or failed CELLs quickly.",
            "/operations-portal/dashboard"),

        ["/customers"] = new(
            "Customers",
            "The tenants protected by the Forge. Each row is one customer with their recovery tier, region, and onboarding status. Open a customer to see their CELLs and manifests.",
            "/operations-portal/customers"),

        ["/customers/onboard"] = new(
            "Onboard a Customer",
            "Four-step onboarding wizard: identity, tier, regions, and initial CELL layout. Everything captured here is written to the customer record and triggers first-run provisioning.",
            "/operations-portal/customers#onboarding"),

        ["/cells"] = new(
            "CELLs",
            "Every isolated recovery environment across the fleet. Filter by type (Ephemeral / Persistent / Validation / Forensic) to match the scenario. DR Confidence reflects the last validation run.",
            "/architecture/recovery-twin"),

        ["/operations"] = new(
            "Operations",
            "Historical log of every action taken on a CELL: DR validations, provisioning, failover, plugin restart, and clean-room sessions. Useful for audit, RCA, and SLA reporting.",
            "/operations-portal/operations"),

        ["/cleanroom"] = new(
            "Clean Room",
            "Live and recent clean-room sessions. Each session has a 4-check attestation (identity, network, data, audit) before workloads come online. Abort a session at any point if attestation fails.",
            "/architecture/clean-room"),

        ["/plugins"] = new(
            "Plugin Health",
            "Partner plugin instances (Litware, Tailspin, etc.) attached to each CELL stage. Healthy = heartbeat within SLA; Degraded ≥3 failures; Failed ≥5. Restart from the row action menu.",
            "/architecture/plugins"),

        ["/dr-reports"] = new(
            "DR Reports",
            "DR validation results and compliance attestations. Every row is one drill run with RTO/RPO achievement, plugin coverage, and confidence score. Filter by tier to see SLA compliance.",
            "/operations-portal/dr-reports"),

        ["/manifests/designer"] = new(
            "Manifest Designer",
            "Visual editor for BCDR Manifests — the declarative contract for what to recover, from where, and which plugins to use. Start from a template, customize stages, and validate before saving.",
            "/architecture/manifest"),

        ["/manifests/templates"] = new(
            "Recovery Kit Templates",
            "Pre-built manifest templates (Basic, Enterprise DR, Forensic). Clone a template to jump-start a new customer manifest with sensible defaults.",
            "/architecture/manifest#templates"),

        ["/infrastructure"] = new(
            "Infrastructure Discovery",
            "Source-side infrastructure that has been discovered and classified. Use this to validate that everything critical is captured before building a manifest.",
            "/operations-portal/infrastructure"),

        ["/agents"] = new(
            "Agents",
            "The automation agents that run in the Forge (DART/CERT, Sweeper, Reviewers). Each agent exposes its tools, recent runs, and queued actions.",
            "/architecture/agents"),

        ["/agents/queue"] = new(
            "Confirmation Queue",
            "Actions proposed by agents that require human approval before executing. Review the evidence, approve, reject, or defer.",
            "/operations-portal/confirmation-queue"),

        ["/memory"] = new(
            "Operator Memory",
            "Semantic memory captured from agent sessions — the \"why\" behind decisions. Quarantine suspicious entries from here.",
            "/architecture/memory"),

        ["/memory/quarantine"] = new(
            "Memory Quarantine",
            "Memory entries flagged by the redaction scrub. Review and either approve re-indexing or permanently delete.",
            "/architecture/memory#quarantine"),

        ["/capabilities/partners"] = new(
            "Capability Partners",
            "Partner organizations (Litware, Tailspin, Wingtip, etc.) registered with the Forge. Open a partner to see the modules they contribute.",
            "/architecture/partner-ecosystem"),

        ["/capabilities/modules"] = new(
            "Capability Modules",
            "The individual plugin modules each partner contributes, grouped by recovery stage (Ingest / Scan / Recover / Attest / Decommission).",
            "/architecture/plugins#modules"),

        ["/deployments"] = new(
            "Deployment Status",
            "Sample deployment history (demo mode only): provisioning progress, failures and rollbacks across environments. It isn't connected to Azure deployments yet.",
            "/operations-portal/deployments"),

        ["/config"] = new(
            "Configuration",
            "Environment-level toggles: feature flags, agent enablement, and operator preferences that apply to this workspace only.",
            null),

        ["/licenses"] = new(
            "Licenses",
            "Which license the portal's charts library (ApexCharts.js) is used under, who needs a paid one, and how to upgrade. Forge records the license you tell it you hold; it doesn't verify it.",
            null),
    }.ToFrozenDictionary(StringComparer.OrdinalIgnoreCase);

    /// <summary>Get the help entry for a route, falling back to a generic blurb.</summary>
    public static HelpEntry ForRoute(string path)
    {
        // Trim trailing slash for consistency, but preserve "/".
        var key = path.Length > 1 ? path.TrimEnd('/') : path;

        if (_routes.TryGetValue(key, out var entry))
        {
            return entry;
        }

        // Fallback for dynamic routes like /agents/{slug} — try the parent.
        var slash = key.LastIndexOf('/');
        if (slash > 0)
        {
            var parent = key[..slash];
            if (_routes.TryGetValue(parent, out var parentEntry))
            {
                return parentEntry;
            }
        }

        return new HelpEntry(
            "Help",
            "This page is part of the Forge Operations Portal. Press Ctrl+K to jump to another page or ? to see keyboard shortcuts.",
            null);
    }

    /// <summary>Absolute URL into the external manual for this entry (or null).</summary>
    public static string? ManualUrl(HelpEntry entry) =>
        entry.ManualPath is null ? null : $"{ManualBaseUrl}{entry.ManualPath}";
}
