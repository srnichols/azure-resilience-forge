using Forge.ControlPlane.Models;
using Microsoft.Extensions.Diagnostics.HealthChecks;

namespace Forge.ControlPlane.Services;

/// <summary>Reports whether recorded drill results can be read without gating readiness.</summary>
public sealed class ScanResultsHealthCheck(IScanResultsReader reader) : IHealthCheck
{
    public async Task<HealthCheckResult> CheckHealthAsync(
        HealthCheckContext context,
        CancellationToken cancellationToken = default)
    {
        try
        {
            var status = await reader.ProbeAsync(cancellationToken);
            return status.State == ScanResultsState.Ok
                ? Readable()
                : Unreadable(status.Reason ?? ScanResultsReason.ServiceError);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (OperationCanceledException)
        {
            return Unreadable(ScanResultsReason.Timeout);
        }
        catch (DependencyUnavailableException error)
        {
            return Unreadable(LogsQueryScanResultsRunner.ReasonOf(error));
        }
        catch (Exception)
        {
            return Unreadable(ScanResultsReason.ServiceError);
        }
    }

    private static HealthCheckResult Readable() =>
        HealthCheckResult.Healthy(
            "Recorded drill results are readable.",
            data: new Dictionary<string, object> { ["source"] = ScanResultsSources.Workspace });

    private static HealthCheckResult Unreadable(ScanResultsReason reason)
    {
        var reasonName = LogsQueryScanResultsRunner.ReasonName(reason);
        return HealthCheckResult.Degraded(
            $"Recorded drill results can't be read ({reasonName}).",
            data: new Dictionary<string, object>
            {
                ["source"] = ScanResultsSources.Workspace,
                ["reason"] = reasonName,
            });
    }
}
