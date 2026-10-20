using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Station 3 (FORENSICS) — AI-assisted incident investigation via Microsoft
/// Security Copilot. Produces a natural-language investigation summary over the
/// backup/recovery incident: likely root cause + recommended recovery priority.
///
/// The demo implementation (<see cref="DemoSecurityCopilotService"/>) returns a
/// canned, deterministic investigation so the demo works even when Security
/// Compute Units are not provisioned in the tenant.
/// </summary>
public interface ISecurityCopilotService
{
    /// <summary>
    /// Runs an AI investigation over the given incident and returns a
    /// natural-language summary, root cause, and recommended recovery priority.
    /// </summary>
    /// <param name="incidentId">Identifier of the incident/backup being investigated.</param>
    /// <param name="context">Optional free-text context (e.g. detection signal, CELL id).</param>
    /// <param name="ct">Cancels the investigation request.</param>
    /// <exception cref="ArgumentException"><paramref name="incidentId"/> is blank.</exception>
    Task<CopilotInvestigation> InvestigateAsync(
        string incidentId,
        string? context = null,
        CancellationToken ct = default);
}

/// <summary>Result of a Security Copilot forensic investigation.</summary>
/// <param name="IncidentId">The investigated incident identifier.</param>
/// <param name="Summary">Natural-language summary of the incident.</param>
/// <param name="LikelyRootCause">Copilot's assessment of the likely root cause.</param>
/// <param name="RecommendedRecoveryPriority">Ordered recovery priority guidance.</param>
/// <param name="ConfidencePercent">Confidence in the assessment (0–100).</param>
/// <param name="GeneratedBy">Which engine produced this: "security-copilot" (live) or "demo-canned".</param>
/// <param name="GeneratedAt">When the investigation was produced (UTC).</param>
public record CopilotInvestigation(
    string IncidentId,
    string Summary,
    string LikelyRootCause,
    string RecommendedRecoveryPriority,
    int ConfidencePercent,
    string GeneratedBy,
    DateTimeOffset GeneratedAt);
