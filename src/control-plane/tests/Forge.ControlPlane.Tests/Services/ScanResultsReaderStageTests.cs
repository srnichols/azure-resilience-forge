using Azure;
using Azure.Monitor.Query.Models;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using System.Text.Json.Nodes;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The two members that the stage surfaces add to the one results reader: the workspace reader runs them through the cache, the concurrency
/// limit, the status, the log rules and the one failure message of its recorded members, never returns a partial list and never queries for an
/// id that fails the allow-list; the other two readers answer an empty list and <see langword="null"/> through the default members.
/// </summary>
public sealed class ScanResultsReaderStageTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static WorkspaceScanResultsReader Create(
        IScanResultsQueryRunner runner, FakeTimeProvider clock, ScanResultsOptions? options = null, ILogger<WorkspaceScanResultsReader>? logger = null)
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

    [Fact]
    public async Task AnIdThatFailsTheAllowList_NeverRunsAQuery()
    {
        var runner = new FakeRunner();
        IScanResultsReader reader = Create(runner, new FakeTimeProvider());

        Assert.Empty(await reader.ListStageDrillsAsync(new("invalid id", 5), Ct));
        Assert.Null(await reader.GetStageDrillAsync("invalid id", Ct));
        Assert.Null(await reader.GetStageDrillAsync(string.Empty, Ct));
        Assert.Empty(runner.Plans);
        Assert.Equal(ScanResultsState.NotRead, reader.GetStatus().State);
    }

    [Fact]
    public async Task ResultsAreCachedPerPlanAndExpire_AsTheRecordedMembersAre()
    {
        var clock = new FakeTimeProvider();
        var runner = new FakeRunner();
        IScanResultsReader reader = Create(runner, clock);

        var first = await reader.ListStageDrillsAsync(new(null, 5), Ct);
        var second = await reader.ListStageDrillsAsync(new(null, 5), Ct);
        await reader.ListStageDrillsAsync(new("cell-a", 5), Ct);

        Assert.IsNotType<RecordedStageDrill[]>(first);
        Assert.Same(first, second);
        Assert.Equal(2, runner.Plans.Count);
        Assert.Equal(ScanResultsState.Ok, reader.GetStatus().State);
        clock.Advance(TimeSpan.FromSeconds(31));
        await reader.ListStageDrillsAsync(new(null, 5), Ct);
        Assert.Equal(3, runner.Plans.Count);
        Assert.Equal(clock.GetUtcNow(), reader.GetStatus().CheckedAt);
    }

    [Fact]
    public async Task AZeroCacheRepeatsTheQuery()
    {
        var runner = new FakeRunner();
        IScanResultsReader reader = Create(runner, new FakeTimeProvider(), new ScanResultsOptions { CacheSeconds = 0 });

        await reader.ListStageDrillsAsync(new(null, 5), Ct);
        await reader.ListStageDrillsAsync(new(null, 5), Ct);

        Assert.Equal(2, runner.Plans.Count);
    }

    [Fact]
    public async Task TheQueriesAreTheStagePlans_NotThoseOfTheRecordedMembers()
    {
        var runner = new FakeRunner();
        var options = new ScanResultsOptions();
        var builder = new ScanResultsQueryBuilder(options);
        IScanResultsReader reader = Create(runner, new FakeTimeProvider(), options);

        await reader.ListStageDrillsAsync(new(null, 50), Ct);
        await reader.ListStageDrillsAsync(new("vtwin-dev-001", 50), Ct);
        await reader.GetStageDrillAsync("val-20260418-abc", Ct);

        Assert.Equal(
            new[] { builder.StageList(new(null, 50)), builder.StageList(new("vtwin-dev-001", 50)), builder.StageDetail("val-20260418-abc") },
            runner.Plans.ToArray());
        Assert.All(runner.Plans, plan => Assert.Contains("StageModuleResults", plan.Kql, StringComparison.Ordinal));
    }

    [Fact]
    public async Task AFailureIsNotCached_RecordsUnavailable_AndNeverReturnsAPartialList()
    {
        var clock = new FakeTimeProvider();
        var runner = new FakeRunner { Fail = true, Table = StageRowFixtures.Table(StageRowFixtures.Row("both.json")) };
        IScanResultsReader reader = Create(runner, clock);

        var error = await Assert.ThrowsAsync<DependencyUnavailableException>(() => reader.ListStageDrillsAsync(new(null, 5), Ct));

        Assert.Equal("Recorded drill results can't be read from the workspace (service-error).", error.Message);
        Assert.Equal(ScanResultsState.Unavailable, reader.GetStatus().State);
        Assert.Equal(ScanResultsReason.ServiceError, reader.GetStatus().Reason);
        runner.Fail = false;
        var drills = await reader.ListStageDrillsAsync(new(null, 5), Ct);
        Assert.Single(drills);
        Assert.Equal(2, runner.Plans.Count);
        Assert.Equal(ScanResultsState.Ok, reader.GetStatus().State);
        Assert.Null(reader.GetStatus().Reason);
    }

    [Fact]
    public async Task TheFailureMessageAndTheLogLinesAreThoseOfTheRecordedMembers_AndCarryNeitherTheWorkspaceNorARowText()
    {
        var workspace = Guid.NewGuid().ToString();
        var options = new ScanResultsOptions { WorkspaceId = workspace };
        var client = new LogsQueryScanResultsRunnerTests.FakeClient { Failure = new RequestFailedException(403, $"private-canary {workspace}") };
        var logs = new CaptureLogger();
        var reader = Create(new LogsQueryScanResultsRunner(client, options), new FakeTimeProvider(), options, logs);

        var recorded = await Assert.ThrowsAsync<DependencyUnavailableException>(() => reader.ListValidationsAsync(new(null, 5), Ct));
        var stage = await Assert.ThrowsAsync<DependencyUnavailableException>(() => reader.ListStageDrillsAsync(new(null, 5), Ct));
        var detail = await Assert.ThrowsAsync<DependencyUnavailableException>(() => reader.GetStageDrillAsync("val-example-001", Ct));

        Assert.Equal(recorded.Message, stage.Message);
        Assert.Equal(recorded.Message, detail.Message);
        Assert.Null(stage.InnerException);
        Assert.Equal(ScanResultsReason.AccessDenied, reader.GetStatus().Reason);
        Assert.Equal(3, logs.Entries.Count);
        Assert.All(logs.Entries, entry =>
        {
            Assert.Contains("access-denied", entry.Message, StringComparison.Ordinal);
            Assert.Contains(ScanResultsSources.Workspace, entry.Message, StringComparison.Ordinal);
            Assert.DoesNotContain("private-canary", entry.Message, StringComparison.Ordinal);
            Assert.DoesNotContain(workspace, entry.Message, StringComparison.Ordinal);
            Assert.Null(entry.Exception);
        });
        Assert.DoesNotContain(workspace, stage.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public async Task ListAndDetailParseTheStageColumns_AndTheLogsNeverExposeRowContent()
    {
        var canary = "CANARY-" + Guid.NewGuid();
        var poisoned = StageRowFixtures.Clone(StageRowFixtures.Row("both.json"));

        // A canary on its own would be a valid id; with a blank in it the row fails the id rule, is rejected, and its text must reach no log line.
        poisoned["ValidationId"] = canary + " is not an id";
        var runner = new FakeRunner { Table = StageRowFixtures.Table(StageRowFixtures.Row("both.json"), poisoned) };
        var logs = new CaptureLogger();
        IScanResultsReader reader = Create(runner, new FakeTimeProvider(), logger: logs);

        var list = await reader.ListStageDrillsAsync(new(null, 5), Ct);
        var detail = await reader.GetStageDrillAsync("val-both-001", Ct);

        var drill = Assert.Single(list);
        Assert.Equal("val-both-001", drill.Drill.ValidationId);
        Assert.Equal(5, drill.Modules.Length);
        Assert.Equal("val-both-001", detail!.Drill.ValidationId);
        Assert.Contains("ValidationId", runner.Plans[1].Kql, StringComparison.Ordinal);
        Assert.All(logs.Entries, entry =>
        {
            Assert.DoesNotContain(canary, entry.Message, StringComparison.Ordinal);
            Assert.Null(entry.Exception);
            Assert.Contains(ScanResultsSources.Workspace, entry.Message, StringComparison.Ordinal);
        });
        Assert.Contains(logs.Entries, entry => entry.Message.Contains("2 rows, 3 rejected", StringComparison.Ordinal));
    }

    [Fact]
    public async Task OneConcurrencyLimitCoversTheRecordedAndTheStageMembers_AndAWaitingCallerCanCancel()
    {
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var runner = new BlockingRunner(started, release);
        var options = new ScanResultsOptions { MaxConcurrentQueries = 1, CacheSeconds = 0 };
        IScanResultsReader reader = Create(runner, new FakeTimeProvider(), options);

        var recorded = reader.ListValidationsAsync(new(null, 5), Ct);
        await started.Task.WaitAsync(Ct);
        using var cancellation = new CancellationTokenSource();
        var waiting = reader.ListStageDrillsAsync(new(null, 5), cancellation.Token);
        var detail = reader.GetStageDrillAsync("val-example-001", cancellation.Token);
        await Task.Delay(50, Ct);
        Assert.Equal(1, runner.Calls);
        cancellation.Cancel();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => waiting);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => detail);
        Assert.Equal(1, runner.Calls);
        release.SetResult();
        await recorded;
    }

    [Fact]
    public async Task TheDemoAndUnconfiguredReaders_AnswerAnEmptyListAndNullThroughTheDefaultMembers_AndNeverThrow()
    {
        foreach (IScanResultsReader reader in new IScanResultsReader[] { new DemoScanResultsReader(), new UnconfiguredScanResultsReader() })
        {
            Assert.Empty(await reader.ListStageDrillsAsync(new(null, 50), Ct));
            Assert.Empty(await reader.ListStageDrillsAsync(new("cell-a", 50), Ct));
            Assert.Null(await reader.GetStageDrillAsync("val-1", Ct));
            Assert.Null(await reader.GetStageDrillAsync("not an id", Ct));
        }
    }

    [Fact]
    public async Task AReaderThatKnowsOnlyTheMembersOfTheScanPlans_CompilesUnchanged_AndAnswersTheDefaults()
    {
        IScanResultsReader reader = new OnlyTheRecordedMembers();

        Assert.Empty(await reader.ListStageDrillsAsync(new(null, 50), Ct));
        Assert.Null(await reader.GetStageDrillAsync("val-1", Ct));
    }

    private sealed class OnlyTheRecordedMembers : IScanResultsReader
    {
        public string Source => ScanResultsSources.Demo;

        public ScanResultsStatus GetStatus() => new(Source, ScanResultsState.Ok);

        public Task<IReadOnlyList<RecordedDrill>> ListValidationsAsync(ScanResultsQuery query, CancellationToken ct = default) =>
            Task.FromResult<IReadOnlyList<RecordedDrill>>([]);

        public Task<RecordedDrill?> GetValidationAsync(string validationId, CancellationToken ct = default) => Task.FromResult<RecordedDrill?>(null);

        public Task<ScanResultsStatus> ProbeAsync(CancellationToken ct = default) => Task.FromResult(GetStatus());
    }

    private sealed class FakeRunner : IScanResultsQueryRunner
    {
        public List<ScanResultsQueryPlan> Plans { get; } = [];

        public bool Fail { get; set; }

        public LogsTable Table { get; set; } = MonitorQueryModelFactory.LogsTable("test", [], []);

        public Task<LogsTable> RunAsync(ScanResultsQueryPlan plan, CancellationToken ct = default)
        {
            Plans.Add(plan);
            if (Fail)
            {
                throw new DependencyUnavailableException("Recorded drill results can't be read from the workspace (service-error).");
            }

            return Task.FromResult(Table);
        }
    }

    private sealed class BlockingRunner(TaskCompletionSource started, TaskCompletionSource release) : IScanResultsQueryRunner
    {
        private int calls;

        public int Calls => Volatile.Read(ref calls);

        public async Task<LogsTable> RunAsync(ScanResultsQueryPlan plan, CancellationToken ct = default)
        {
            Interlocked.Increment(ref calls);
            started.TrySetResult();
            await release.Task.WaitAsync(ct);
            return MonitorQueryModelFactory.LogsTable("test", [], []);
        }
    }

    private sealed class CaptureLogger : ILogger<WorkspaceScanResultsReader>
    {
        public List<(string Message, Exception? Exception)> Entries { get; } = [];

        public IDisposable? BeginScope<TState>(TState state)
            where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => true;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter) =>
            Entries.Add((formatter(state, exception), exception));
    }
}
