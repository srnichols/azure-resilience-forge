using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Demo seeds remain in the drill service, not in the recorded-results feed.</summary>
public sealed class DemoScanResultsReader : IScanResultsReader
{
    public string Source => ScanResultsSources.Demo;
    public ScanResultsStatus GetStatus() => new(Source, ScanResultsState.Ok);
    public Task<IReadOnlyList<RecordedDrill>> ListValidationsAsync(ScanResultsQuery query, CancellationToken ct = default)
        => Task.FromResult<IReadOnlyList<RecordedDrill>>(Array.Empty<RecordedDrill>());
    public Task<RecordedDrill?> GetValidationAsync(string validationId, CancellationToken ct = default)
        => Task.FromResult<RecordedDrill?>(null);
    public Task<ScanResultsStatus> ProbeAsync(CancellationToken ct = default) => Task.FromResult(GetStatus());
}
