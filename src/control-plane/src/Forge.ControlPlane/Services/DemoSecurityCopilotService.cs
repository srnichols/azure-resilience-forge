using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Microsoft.Extensions.Logging;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Demo implementation of <see cref="ISecurityCopilotService"/>. Returns a
/// deterministic, canned investigation so Station 3 (FORENSICS) works in the
/// Contoso demo without provisioned Security Compute Units.
///
/// Emits a <see cref="TaskEvent"/> to the <see cref="ForgeEventHub"/> so the
/// portal pipeline page (/pipeline) lights up the FORENSICS station live.
///
/// Layer: service (business logic). No HTTP, no data access. A live
/// implementation would call the Security Copilot API here instead.
/// </summary>
public sealed partial class DemoSecurityCopilotService : ISecurityCopilotService
{
    private readonly ForgeEventHub _eventHub;
    private readonly ILogger<DemoSecurityCopilotService> _log;
    private readonly TimeProvider _time;

    public DemoSecurityCopilotService(
        ForgeEventHub eventHub,
        ILogger<DemoSecurityCopilotService> log,
        TimeProvider timeProvider)
    {
        _eventHub = eventHub ?? throw new ArgumentNullException(nameof(eventHub));
        _log = log;
        _time = timeProvider;
    }

    public async Task<CopilotInvestigation> InvestigateAsync(
        string incidentId,
        string? context = null,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(incidentId);

        LogInvestigating(incidentId, context ?? "(none)");

        var contextNote = string.IsNullOrWhiteSpace(context)
            ? string.Empty
            : $" Context supplied: {context}.";

        var investigation = new CopilotInvestigation(
            IncidentId: incidentId,
            Summary:
                $"Incident {incidentId}: a ransomware-class encryption pattern was detected across the " +
                $"backed-up file set during the SCAN station. Defender for Storage flagged malware in the " +
                $"ingested blobs and Purview classified PII/financial data in the affected shares.{contextNote}",
            LikelyRootCause:
                "Initial access via a compromised identity (risky sign-in), followed by lateral movement " +
                "and mass file encryption. The backup captured the pre-encryption restore point ~6 hours prior.",
            RecommendedRecoveryPriority:
                "1) Restore identity/directory services into an isolated Recovery Twin. " +
                "2) Recover PII/financial-classified shares first (regulatory exposure). " +
                "3) Validate with a chaos fault before promoting to production.",
            ConfidencePercent: 82,
            GeneratedBy: "demo-canned",
            GeneratedAt: _time.GetUtcNow());

        // Light up Station 3 (FORENSICS) on the live pipeline view.
        await _eventHub.BroadcastAsync(new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "forensics.copilot.investigation.completed",
            Source = "security-copilot",
            Payload = new
            {
                investigation.IncidentId,
                investigation.ConfidencePercent,
                investigation.GeneratedBy
            }
        });

        return investigation;
    }

    [LoggerMessage(Level = LogLevel.Information, Message = "Security Copilot (demo) investigating incident {IncidentId}. Context: {Context}")]
    private partial void LogInvestigating(string incidentId, string context);
}
