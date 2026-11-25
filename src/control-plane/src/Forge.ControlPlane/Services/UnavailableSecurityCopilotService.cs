namespace Forge.ControlPlane.Services;

/// <summary>
/// The Security Copilot service of a host that is not in demo mode. No live implementation exists yet, and
/// <see cref="DemoSecurityCopilotService"/> answers with a canned investigation that an agent would take for a real
/// one, so this refuses instead.
/// </summary>
public sealed class UnavailableSecurityCopilotService : ISecurityCopilotService
{
    /// <summary>What a caller is told: the investigation is a demo feature, not an outage.</summary>
    public const string Refusal =
        "Security Copilot investigations are served only in demo mode: no live Security Copilot service is connected to this host.";

    public Task<CopilotInvestigation> InvestigateAsync(
        string incidentId,
        string? context = null,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(incidentId);
        throw new BusinessRuleException(Refusal);
    }
}
