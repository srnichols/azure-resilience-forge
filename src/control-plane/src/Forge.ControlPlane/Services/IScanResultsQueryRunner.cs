using Azure.Monitor.Query.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Runs a bounded recorded-drill query.</summary>
public interface IScanResultsQueryRunner
{
    Task<LogsTable> RunAsync(ScanResultsQueryPlan plan, CancellationToken ct = default);
}
