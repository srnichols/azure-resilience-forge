using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Reads recorded drills without exposing the source's transport or untrusted rows.</summary>
public interface IScanResultsReader
{
    string Source { get; }
    ScanResultsStatus GetStatus();
    Task<IReadOnlyList<RecordedDrill>> ListValidationsAsync(ScanResultsQuery query, CancellationToken ct = default);
    Task<RecordedDrill?> GetValidationAsync(string validationId, CancellationToken ct = default);
    Task<ScanResultsStatus> ProbeAsync(CancellationToken ct = default);
}
