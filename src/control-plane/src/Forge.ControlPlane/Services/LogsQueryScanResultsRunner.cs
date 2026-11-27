using Azure;
using Azure.Monitor.Query;
using Azure.Monitor.Query.Models;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Runs recorded-drill queries without exposing SDK failures to callers.</summary>
public sealed class LogsQueryScanResultsRunner(LogsQueryClient client, ScanResultsOptions options) : IScanResultsQueryRunner
{
    private const string ReasonKey = "ScanResultsReason";

    public async Task<LogsTable> RunAsync(ScanResultsQueryPlan plan, CancellationToken ct = default)
    {
        LogsQueryResult result;
        try
        {
            var response = await client.QueryWorkspaceAsync(options.WorkspaceId, plan.Kql,
                new QueryTimeRange(plan.Lookback),
                new LogsQueryOptions { ServerTimeout = TimeSpan.FromSeconds(options.QueryTimeoutSeconds), AllowPartialErrors = false }, ct);
            result = response.Value;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch (OperationCanceledException)
        {
            throw Failure(ScanResultsReason.Timeout);
        }
        catch (RequestFailedException error)
        {
            throw Failure(error.Status switch
            {
                401 or 403 => ScanResultsReason.AccessDenied,
                404 => ScanResultsReason.NotFound,
                400 => ScanResultsReason.QueryRejected,
                429 => ScanResultsReason.Throttled,
                408 or 504 => ScanResultsReason.Timeout,
                _ => ScanResultsReason.ServiceError,
            });
        }
        catch (Exception)
        {
            throw Failure(ScanResultsReason.ServiceError);
        }
        return result.Status switch
        {
            LogsQueryResultStatus.Success when result.AllTables.Count == 1 => result.Table,
            LogsQueryResultStatus.PartialFailure => throw Failure(ScanResultsReason.PartialResult),
            _ => throw Failure(ScanResultsReason.ServiceError),
        };
    }

    internal static DependencyUnavailableException Failure(ScanResultsReason reason)
    {
        var exception = new DependencyUnavailableException(
            $"Recorded drill results can't be read from the workspace ({ReasonName(reason)}).");
        exception.Data[ReasonKey] = reason;
        return exception;
    }

    internal static ScanResultsReason ReasonOf(DependencyUnavailableException exception) =>
        exception.Data[ReasonKey] is ScanResultsReason reason && Enum.IsDefined(reason)
            ? reason : ScanResultsReason.ServiceError;

    internal static string ReasonName(ScanResultsReason reason) => reason switch
    {
        ScanResultsReason.AccessDenied => "access-denied",
        ScanResultsReason.NotFound => "not-found",
        ScanResultsReason.QueryRejected => "query-rejected",
        ScanResultsReason.Throttled => "throttled",
        ScanResultsReason.Timeout => "timeout",
        ScanResultsReason.PartialResult => "partial-result",
        _ => "service-error",
    };
}
