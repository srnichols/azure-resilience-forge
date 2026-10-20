namespace Forge.ControlPlane.Branding;

/// <summary>
/// Canonical user-facing labels and brand colors for the Azure Resilience Forge.
/// Source-of-truth: public HTML pages (architecture-recovery-twin.html, cell-lifecycle.html).
/// Keep in sync with shared-styles.css palette.
/// </summary>
public static class ForgeBrand
{
    /// <summary>Short product name for headers.</summary>
    public const string ShortName = "The Forge";

    /// <summary>Full product name for footers, page titles, accessible labels.</summary>
    public const string FullName = "Azure Resilience Forge";

    /// <summary>Sub-brand for the operator portal.</summary>
    public const string PortalName = "Operations Portal";

    // ───────── Brand palette (matches shared-styles.css) ─────────
    public const string AzureBlue = StatusColors.Info;           // Recovery Twin
    public const string AzureCyan = "var(--accent-cyan)";           // Recovery Twin (light)
    public const string ValidationGreen = "var(--accent-green-brand)"; // Validation Twin
    public const string ForensicRed = StatusColors.Critical;     // Forensic CELL
    public const string AnalyticsPurple = "var(--accent-purple)";   // Analytics

    /// <summary>Brand-correct CELL type display label.</summary>
    public static string CellTypeLabel(Models.CellType type) => type switch
    {
        Models.CellType.RecoveryTwinPersistent => "Recovery Twin (Persistent)",
        Models.CellType.RecoveryTwinEphemeral => "Recovery Twin (Ephemeral)",
        Models.CellType.ValidationTwin => "Validation Twin",
        Models.CellType.Forensic => "Forensic CELL",
        Models.CellType.Analytics => "Analytics",
        _ => type.ToString(),
    };

    /// <summary>Brand-correct CELL type short tag (for badges).</summary>
    public static string CellTypeTag(Models.CellType type) => type switch
    {
        Models.CellType.RecoveryTwinPersistent => "Recovery · Persistent",
        Models.CellType.RecoveryTwinEphemeral => "Recovery · Ephemeral",
        Models.CellType.ValidationTwin => "Validation",
        Models.CellType.Forensic => "Forensic",
        Models.CellType.Analytics => "Analytics",
        _ => type.ToString(),
    };

    /// <summary>Brand color for a CELL type — used in badges, charts, headings.</summary>
    public static string CellTypeColor(Models.CellType type) => type switch
    {
        Models.CellType.RecoveryTwinPersistent => AzureBlue,
        Models.CellType.RecoveryTwinEphemeral => AzureCyan,
        Models.CellType.ValidationTwin => ValidationGreen,
        Models.CellType.Forensic => ForensicRed,
        Models.CellType.Analytics => AnalyticsPurple,
        _ => StatusColors.Disabled,
    };

    /// <summary>One-line description of a CELL type (for tooltips / empty states).</summary>
    public static string CellTypeDescription(Models.CellType type) => type switch
    {
        Models.CellType.RecoveryTwinPersistent => "Pre-staged recovery environment, deallocated until incident",
        Models.CellType.RecoveryTwinEphemeral => "On-demand recovery environment, destroyed after use",
        Models.CellType.ValidationTwin => "Proactive DR validation — always ephemeral",
        Models.CellType.Forensic => "Post-breach forensics and ransomware simulation",
        Models.CellType.Analytics => "Telemetry analytics workload",
        _ => string.Empty,
    };
}
