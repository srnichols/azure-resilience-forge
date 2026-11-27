using Azure;
using Azure.Monitor.Query;
using Azure.Monitor.Query.Models;
using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class LogsQueryScanResultsRunnerTests
{
    [Theory]
    [InlineData(401, "access-denied")]
    [InlineData(403, "access-denied")]
    [InlineData(404, "not-found")]
    [InlineData(400, "query-rejected")]
    [InlineData(429, "throttled")]
    [InlineData(408, "timeout")]
    [InlineData(504, "timeout")]
    [InlineData(503, "service-error")]
    [InlineData(418, "service-error")]
    public async Task FailuresAreClassifiedWithoutLeakingSdkText(int status, string reason)
    {
        var workspace = Guid.NewGuid().ToString();
        var errorCode = $"private-canary-code-{workspace}";
        var client = new FakeClient
        {
            Failure = new RequestFailedException(status, $"canary {workspace}", errorCode, innerException: null),
        };
        var runner = new LogsQueryScanResultsRunner(client, new ScanResultsOptions { WorkspaceId = workspace });
        var error = await Assert.ThrowsAsync<DependencyUnavailableException>(
            () => runner.RunAsync(new ScanResultsQueryPlan("query-canary", TimeSpan.FromDays(3), 1), TestContext.Current.CancellationToken));
        Assert.Equal($"Recorded drill results can't be read from the workspace ({reason}).", error.Message);
        Assert.Null(error.InnerException);
        Assert.DoesNotContain(workspace, error.ToString(), StringComparison.Ordinal);
        Assert.DoesNotContain("canary", error.ToString(), StringComparison.Ordinal);
        Assert.DoesNotContain(errorCode, error.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public async Task SuccessPassesTheBoundedPlanAndOptions()
    {
        var workspace = Guid.NewGuid().ToString();
        var client = new FakeClient();
        var runner = new LogsQueryScanResultsRunner(client, new ScanResultsOptions
        {
            WorkspaceId = workspace, QueryTimeoutSeconds = 12,
        });
        var plan = new ScanResultsQueryPlan("approved query", TimeSpan.FromDays(5), 3);
        var response = await client.QueryWorkspaceAsync(workspace, plan.Kql, new QueryTimeRange(plan.Lookback),
            new LogsQueryOptions(), TestContext.Current.CancellationToken);
        Assert.Equal(LogsQueryResultStatus.Success, response.Value.Status);
        Assert.Same(client.Table, await runner.RunAsync(plan, TestContext.Current.CancellationToken));
        Assert.Equal(workspace, client.Workspace);
        Assert.Equal(plan.Kql, client.Query);
        Assert.Equal(new QueryTimeRange(plan.Lookback), client.Range);
        Assert.Equal(TimeSpan.FromSeconds(12), client.Options!.ServerTimeout);
        Assert.False(client.Options.AllowPartialErrors);
    }

    [Fact]
    public async Task CancellationOnlyPropagatesForTheCaller()
    {
        var cancellation = new OperationCanceledException("sdk timeout");
        var client = new FakeClient { Failure = cancellation };
        var runner = new LogsQueryScanResultsRunner(client, new ScanResultsOptions());
        var plan = new ScanResultsQueryPlan("query", TimeSpan.FromDays(1), 1);
        var error = await Assert.ThrowsAsync<DependencyUnavailableException>(() => runner.RunAsync(plan, TestContext.Current.CancellationToken));
        Assert.Contains("(timeout)", error.Message, StringComparison.Ordinal);
        using var source = new CancellationTokenSource();
        source.Cancel();
        Assert.Same(cancellation, await Assert.ThrowsAsync<OperationCanceledException>(() => runner.RunAsync(plan, source.Token)));
    }

    [Theory]
    [InlineData(true, "partial-result")]
    [InlineData(false, "service-error")]
    public async Task FailedAndPartialResultsAreNeverReturned(bool hasTable, string reason)
    {
        var client = new FakeClient { HasError = true, HasTable = hasTable };
        var runner = new LogsQueryScanResultsRunner(client, new ScanResultsOptions());
        var plan = new ScanResultsQueryPlan("query", TimeSpan.FromDays(1), 1);
        var error = await Assert.ThrowsAsync<DependencyUnavailableException>(
            () => runner.RunAsync(plan, TestContext.Current.CancellationToken));
        Assert.Equal($"Recorded drill results can't be read from the workspace ({reason}).", error.Message);
        Assert.Null(error.InnerException);
    }

    [Fact]
    public async Task UnclassifiedExceptionsAreSanitized()
    {
        var client = new FakeClient { Failure = new InvalidOperationException("private-canary") };
        var runner = new LogsQueryScanResultsRunner(client, new ScanResultsOptions());
        var error = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            runner.RunAsync(new ScanResultsQueryPlan("query", TimeSpan.FromDays(1), 1), TestContext.Current.CancellationToken));
        Assert.Equal("Recorded drill results can't be read from the workspace (service-error).", error.Message);
        Assert.Null(error.InnerException);
    }

    internal sealed class FakeClient : LogsQueryClient
    {
        public Exception? Failure { get; set; }
        public string? Workspace { get; private set; }
        public string? Query { get; private set; }
        public QueryTimeRange Range { get; private set; }
        public LogsQueryOptions? Options { get; private set; }
        public bool HasError { get; set; }
        public bool HasTable { get; set; } = true;
        public LogsTable Table { get; } = MonitorQueryModelFactory.LogsTable("test", [], []);

        public override Task<Response<LogsQueryResult>> QueryWorkspaceAsync(
            string workspaceId, string query, QueryTimeRange timeRange, LogsQueryOptions options,
            CancellationToken cancellationToken = default)
        {
            Workspace = workspaceId;
            Query = query;
            Range = timeRange;
            Options = options;
            if (Failure is not null) throw Failure;
            var empty = BinaryData.FromString("null");
            var error = HasError ? BinaryData.FromString("""{"code":"test","message":"private-canary"}""") : empty;
            var result = MonitorQueryModelFactory.LogsQueryResult(HasTable ? [Table] : [], empty, empty, error);
            if (HasError)
                typeof(LogsQueryResult).GetProperty(nameof(LogsQueryResult.Status))!.SetValue(result,
                    HasTable ? LogsQueryResultStatus.PartialFailure : LogsQueryResultStatus.Failure);
            return Task.FromResult(Response.FromValue(result, Mock.Of<Response>()));
        }
    }
}
