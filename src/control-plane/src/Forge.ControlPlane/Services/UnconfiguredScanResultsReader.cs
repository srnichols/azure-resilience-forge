using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Explicit empty source for hosts without a workspace.</summary>
public sealed class UnconfiguredScanResultsReader : IScanResultsReader
{
    public string Source => ScanResultsSources.Unconfigured;
    public ScanResultsStatus GetStatus() => new(Source, ScanResultsState.NotConfigured);
    public Task<IReadOnlyList<RecordedDrill>> ListValidationsAsync(ScanResultsQuery query, CancellationToken ct = default)
        => Task.FromResult<IReadOnlyList<RecordedDrill>>(Array.Empty<RecordedDrill>());
    public Task<RecordedDrill?> GetValidationAsync(string validationId, CancellationToken ct = default)
        => Task.FromResult<RecordedDrill?>(null);
    public Task<ScanResultsStatus> ProbeAsync(CancellationToken ct = default) => Task.FromResult(GetStatus());
}
