using Azure.Monitor.Query.Models;
using Azure;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Time.Testing;
using System.Text.Json;
using System.Text.Json.Nodes;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class WorkspaceScanResultsReaderTests
{
    [Fact]
    public async Task InvalidIdentifiersNeverQuery()
    {
        var runner = new FakeRunner();
        var reader = Create(runner, new FakeTimeProvider());
        Assert.Empty(await reader.ListValidationsAsync(new("invalid id", 5), TestContext.Current.CancellationToken));
        Assert.Null(await reader.GetValidationAsync("invalid id", TestContext.Current.CancellationToken));
        Assert.Empty(runner.Plans);
        Assert.Equal(ScanResultsState.NotRead, reader.GetStatus().State);
    }

    [Fact]
    public async Task ResultsAreCachedPerPlanAndExpire()
    {
        var clock = new FakeTimeProvider();
        var runner = new FakeRunner();
        var reader = Create(runner, clock);
        var first = await reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken);
        var second = await reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken);
        await reader.ListValidationsAsync(new("cell-a", 5), TestContext.Current.CancellationToken);
        Assert.IsNotType<RecordedDrill[]>(first);
        Assert.Same(first, second);
        Assert.Equal(2, runner.Plans.Count);
        Assert.Equal(ScanResultsState.Ok, reader.GetStatus().State);
        clock.Advance(TimeSpan.FromSeconds(31));
        await reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken);
        Assert.Equal(3, runner.Plans.Count);
        Assert.Equal(clock.GetUtcNow(), reader.GetStatus().CheckedAt);
    }

    [Fact]
    public async Task FailureIsNotCachedAndRecordsUnavailable()
    {
        var clock = new FakeTimeProvider();
        var runner = new FakeRunner { Fail = true };
        var reader = Create(runner, clock);
        await Assert.ThrowsAsync<DependencyUnavailableException>(() => reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken));
        Assert.Equal(ScanResultsState.Unavailable, reader.GetStatus().State);
        Assert.Equal(ScanResultsReason.ServiceError, reader.GetStatus().Reason);
        runner.Fail = false;
        await reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken);
        Assert.Equal(2, runner.Plans.Count);
        Assert.Equal(ScanResultsState.Ok, reader.GetStatus().State);
        Assert.Null(reader.GetStatus().Reason);
    }

    [Fact]
    public async Task ProbeIsThrottledForOneMinute()
    {
        var clock = new FakeTimeProvider();
        var runner = new FakeRunner();
        var reader = Create(runner, clock);
        await reader.ProbeAsync(TestContext.Current.CancellationToken);
        await reader.ProbeAsync(TestContext.Current.CancellationToken);
        Assert.Single(runner.Plans);
        clock.Advance(TimeSpan.FromSeconds(60));
        await reader.ProbeAsync(TestContext.Current.CancellationToken);
        Assert.Equal(2, runner.Plans.Count);
    }

    [Fact]
    public async Task ListAndDetailParseRowsAndLogsNeverExposeRowContent()
    {
        var clock = new FakeTimeProvider();
        var logs = new CaptureLogger();
        var runner = new FakeRunner { Table = FixtureTable() };
        var reader = Create(runner, clock, logger: logs);
        var list = await reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken);
        Assert.Equal("val-example-001", Assert.Single(list).ValidationId);
        var detail = await reader.GetValidationAsync("val-example-001", TestContext.Current.CancellationToken);
        Assert.Equal("val-example-001", detail!.ValidationId);
        Assert.Contains("ValidationId", runner.Plans[1].Kql, StringComparison.Ordinal);
        Assert.All(logs.Entries, entry =>
        {
            Assert.DoesNotContain("private-canary", entry.Message, StringComparison.Ordinal);
            Assert.Null(entry.Exception);
            Assert.Contains(ScanResultsSources.Workspace, entry.Message, StringComparison.Ordinal);
        });
        Assert.Contains(logs.Entries, entry => entry.Message.Contains("2 rows, 1 rejected", StringComparison.Ordinal));
    }

    [Fact]
    public async Task ZeroCacheRepeatsQueriesAndProbeCachesFailures()
    {
        var runner = new FakeRunner();
        var clock = new FakeTimeProvider();
        var reader = Create(runner, clock, new ScanResultsOptions { CacheSeconds = 0 });
        await reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken);
        await reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken);
        Assert.Equal(2, runner.Plans.Count);
        runner.Fail = true;
        var failure = await reader.ProbeAsync(TestContext.Current.CancellationToken);
        Assert.Equal(ScanResultsState.Unavailable, failure.State);
        Assert.Equal(ScanResultsReason.ServiceError, failure.Reason);
        await reader.ProbeAsync(TestContext.Current.CancellationToken);
        Assert.Equal(3, runner.Plans.Count);
    }

    [Fact]
    public async Task FailureLogsOnlyTheSourceAndReason()
    {
        var workspace = Guid.NewGuid().ToString();
        var client = new LogsQueryScanResultsRunnerTests.FakeClient
        {
            Failure = new RequestFailedException(403, $"private-canary {workspace}"),
        };
        var options = new ScanResultsOptions { WorkspaceId = workspace };
        var logs = new CaptureLogger();
        var reader = Create(new LogsQueryScanResultsRunner(client, options), new FakeTimeProvider(), options, logs);
        var error = await Assert.ThrowsAsync<DependencyUnavailableException>(
            () => reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken));
        Assert.Equal(ScanResultsReason.AccessDenied, reader.GetStatus().Reason);
        Assert.DoesNotContain(workspace, error.ToString(), StringComparison.Ordinal);
        var entry = Assert.Single(logs.Entries);
        Assert.Contains("access-denied", entry.Message, StringComparison.Ordinal);
        Assert.Contains(ScanResultsSources.Workspace, entry.Message, StringComparison.Ordinal);
        Assert.DoesNotContain("private-canary", entry.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(workspace, entry.Message, StringComparison.Ordinal);
        Assert.Null(entry.Exception);
    }

    [Fact]
    public async Task QueriesAreBoundedAndWaitingCallerCanCancel()
    {
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var runner = new BlockingRunner(started, release);
        var options = new ScanResultsOptions { MaxConcurrentQueries = 1, CacheSeconds = 0 };
        var reader = Create(runner, new FakeTimeProvider(), options);
        var first = reader.ListValidationsAsync(new(null, 5), TestContext.Current.CancellationToken);
        await started.Task.WaitAsync(TestContext.Current.CancellationToken);
        using var cancellation = new CancellationTokenSource();
        var second = reader.GetValidationAsync("val-example-001", cancellation.Token);
        cancellation.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => second);
        Assert.Equal(1, runner.Calls);
        release.SetResult();
        await first;
    }

    private static WorkspaceScanResultsReader Create(IScanResultsQueryRunner runner, FakeTimeProvider clock,
        ScanResultsOptions? options = null, ILogger<WorkspaceScanResultsReader>? logger = null)
    {
        options ??= new ScanResultsOptions();
        return new(new WorkspaceScanResultsReaderDependencies
        {
            Runner = runner,
            Builder = new ScanResultsQueryBuilder(options),
            Parser = new ScanResultsRowParser(),
            Options = options,
            Clock = clock,
            Logger = logger ?? NullLogger<WorkspaceScanResultsReader>.Instance,
        });
    }

    private static LogsTable FixtureTable()
    {
        var path = Path.Combine(ScanResultsQueryBuilderTests.RepoRoot(), "tests", "fixtures", "scan-results", "rows", "valid.json");
        var row = JsonNode.Parse(File.ReadAllText(path))!.AsObject();
        var invalid = (JsonObject)row.DeepClone();
        invalid["ValidationId"] = "private-canary bad id";
        var names = row.Select(pair => pair.Key).ToArray();
        var columns = names.Select(name => MonitorQueryModelFactory.LogsTableColumn(name, name switch
        {
            "TimeGenerated" => LogsColumnType.Datetime,
            "SmokeTestResults" or "ScanEngineResults" => LogsColumnType.Dynamic,
            "RTOMet" or "RPOMet" => LogsColumnType.Bool,
            "RTOActualSeconds" or "RTOTargetSeconds" or "RPOActualSeconds" or "RPOTargetSeconds" or
                "ConfidenceScore" or "DataHealthScore" or "InfraHealthScore" or "RecoveryHealthScore" or "SecurityHealthScore" => LogsColumnType.Int,
            _ => LogsColumnType.String,
        })).ToArray();
        var rows = new[] { row, invalid }.Select(item => MonitorQueryModelFactory.LogsTableRow(columns, names.Select(name =>
        {
            var node = item[name];
            if (node is null) return null!;
            if (name == "TimeGenerated") return (object)DateTimeOffset.Parse(node.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture);
            if (name is "SmokeTestResults" or "ScanEngineResults") return JsonSerializer.Serialize(node);
            return JsonSerializer.SerializeToElement(node);
        }))).ToArray();
        return MonitorQueryModelFactory.LogsTable("test", columns, rows);
    }

    private sealed class FakeRunner : IScanResultsQueryRunner
    {
        public List<ScanResultsQueryPlan> Plans { get; } = [];
        public bool Fail { get; set; }
        public LogsTable Table { get; set; } = MonitorQueryModelFactory.LogsTable("test", [], []);

        public Task<LogsTable> RunAsync(ScanResultsQueryPlan plan, CancellationToken ct = default)
        {
            Plans.Add(plan);
            if (Fail) throw new DependencyUnavailableException("Recorded drill results can't be read from the workspace (service-error).");
            return Task.FromResult(Table);
        }
    }

    private sealed class BlockingRunner(TaskCompletionSource started, TaskCompletionSource release) : IScanResultsQueryRunner
    {
        public int Calls { get; private set; }
        public async Task<LogsTable> RunAsync(ScanResultsQueryPlan plan, CancellationToken ct = default)
        {
            Calls++;
            started.TrySetResult();
            await release.Task.WaitAsync(ct);
            return MonitorQueryModelFactory.LogsTable("test", [], []);
        }
    }

    private sealed class CaptureLogger : ILogger<WorkspaceScanResultsReader>
    {
        public List<(string Message, Exception? Exception)> Entries { get; } = [];
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel logLevel) => true;
        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception,
            Func<TState, Exception?, string> formatter) => Entries.Add((formatter(state, exception), exception));
    }
}
