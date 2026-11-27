using Azure.Monitor.Query.Models;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class ScanResultsHealthCheckTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task SuccessfulProbeReportsHealthyWithTheSource()
    {
        var reader = ReaderReturning(new ScanResultsStatus(
            ScanResultsSources.Workspace, ScanResultsState.Ok, DateTimeOffset.UtcNow));

        var report = await RunAsync(reader.Object);

        var entry = report.Entries["scan-results"];
        Assert.Equal(HealthStatus.Healthy, entry.Status);
        Assert.Equal("Recorded drill results are readable.", entry.Description);
        Assert.Equal(ScanResultsSources.Workspace, entry.Data["source"]);
        Assert.DoesNotContain("reason", entry.Data.Keys);
        reader.Verify(r => r.ProbeAsync(It.IsAny<CancellationToken>()), Times.Once);
    }

    [Theory]
    [InlineData(ScanResultsReason.AccessDenied, "access-denied")]
    [InlineData(ScanResultsReason.NotFound, "not-found")]
    [InlineData(ScanResultsReason.QueryRejected, "query-rejected")]
    [InlineData(ScanResultsReason.Throttled, "throttled")]
    [InlineData(ScanResultsReason.Timeout, "timeout")]
    [InlineData(ScanResultsReason.PartialResult, "partial-result")]
    [InlineData(ScanResultsReason.ServiceError, "service-error")]
    public async Task FailedProbeReportsDegradedWithTheReason(ScanResultsReason reason, string reasonName)
    {
        var reader = ReaderReturning(new ScanResultsStatus(
            ScanResultsSources.Workspace, ScanResultsState.Unavailable, DateTimeOffset.UtcNow, reason));

        var report = await RunAsync(reader.Object);

        var entry = report.Entries["scan-results"];
        Assert.Equal(HealthStatus.Degraded, entry.Status);
        Assert.Equal($"Recorded drill results can't be read ({reasonName}).", entry.Description);
        Assert.Equal(ScanResultsSources.Workspace, entry.Data["source"]);
        Assert.Equal(reasonName, entry.Data["reason"]);
        Assert.Null(entry.Exception);
    }

    [Fact]
    public async Task UnexpectedProbeFailureIsDegradedWithoutSensitiveText()
    {
        var workspaceId = Guid.NewGuid().ToString();
        var marker = $"private-row-canary {workspaceId}";
        var reader = ReaderReturning(new ScanResultsStatus(
            ScanResultsSources.Workspace, ScanResultsState.NotRead));
        reader.Setup(r => r.ProbeAsync(It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException(marker));

        var report = await RunAsync(reader.Object);

        var entry = report.Entries["scan-results"];
        Assert.Equal(HealthStatus.Degraded, entry.Status);
        Assert.Equal("Recorded drill results can't be read (service-error).", entry.Description);
        Assert.Equal(ScanResultsSources.Workspace, entry.Data["source"]);
        Assert.Equal("service-error", entry.Data["reason"]);
        Assert.Null(entry.Exception);
        AssertSafe(entry, workspaceId, marker, "private-row-canary");
    }

    [Fact]
    public async Task DependencyUnavailableProbeFailureIsDegradedWithoutSensitiveTextOrReasonMetadata()
    {
        var workspaceId = Guid.NewGuid().ToString();
        var marker = $"private-row-canary {workspaceId}";
        var failure = new DependencyUnavailableException(marker);
        Assert.Empty(failure.Data);
        var reader = ReaderReturning(new ScanResultsStatus(
            ScanResultsSources.Workspace, ScanResultsState.NotRead));
        reader.Setup(r => r.ProbeAsync(It.IsAny<CancellationToken>()))
            .ThrowsAsync(failure);

        var report = await RunAsync(reader.Object);

        var entry = report.Entries["scan-results"];
        Assert.Equal(HealthStatus.Degraded, entry.Status);
        Assert.Equal("Recorded drill results can't be read (service-error).", entry.Description);
        Assert.Equal(ScanResultsSources.Workspace, entry.Data["source"]);
        Assert.Equal("service-error", entry.Data["reason"]);
        Assert.Null(entry.Exception);
        AssertSafe(entry, workspaceId, marker, "private-row-canary");
    }

    [Fact]
    public async Task DependencyUnavailableProbeFailureIsDegradedWithoutItsMessage()
    {
        var workspaceId = Guid.NewGuid().ToString();
        var marker = $"private-row-canary {workspaceId}";
        var reader = ReaderReturning(new ScanResultsStatus(
            ScanResultsSources.Workspace, ScanResultsState.NotRead));
        reader.Setup(r => r.ProbeAsync(It.IsAny<CancellationToken>()))
            .ThrowsAsync(new DependencyUnavailableException(marker));

        var entry = (await RunAsync(reader.Object)).Entries["scan-results"];

        Assert.Equal(HealthStatus.Degraded, entry.Status);
        Assert.Equal("Recorded drill results can't be read (service-error).", entry.Description);
        Assert.Equal(ScanResultsSources.Workspace, entry.Data["source"]);
        Assert.Equal("service-error", entry.Data["reason"]);
        Assert.Null(entry.Exception);
        AssertSafe(entry, workspaceId, marker, "private-row-canary");
    }

    [Fact]
    public async Task HealthServiceUsesTheReadersOneMinuteProbeCache()
    {
        var clock = new FakeTimeProvider();
        var runner = new CountingRunner();
        using var reader = CreateWorkspaceReader(runner, clock);
        await using var services = new ServiceCollection()
            .AddLogging()
            .AddSingleton<IScanResultsReader>(reader)
            .AddHealthChecks().AddCheck<ScanResultsHealthCheck>(
                "scan-results", failureStatus: HealthStatus.Degraded).Services
            .BuildServiceProvider();
        var health = services.GetRequiredService<HealthCheckService>();

        var first = await health.CheckHealthAsync(Ct);
        var second = await health.CheckHealthAsync(Ct);

        Assert.Equal(HealthStatus.Healthy, first.Status);
        Assert.Equal(HealthStatus.Healthy, second.Status);
        Assert.Equal(1, runner.Calls);
    }

    private static Mock<IScanResultsReader> ReaderReturning(ScanResultsStatus status)
    {
        var reader = new Mock<IScanResultsReader>(MockBehavior.Strict);
        reader.SetupGet(r => r.Source).Returns(ScanResultsSources.Workspace);
        reader.Setup(r => r.ProbeAsync(It.IsAny<CancellationToken>())).ReturnsAsync(status);
        return reader;
    }

    private static async Task<HealthReport> RunAsync(IScanResultsReader reader)
    {
        await using var services = new ServiceCollection()
            .AddLogging()
            .AddSingleton(reader)
            .AddHealthChecks().AddCheck<ScanResultsHealthCheck>(
                "scan-results", failureStatus: HealthStatus.Degraded).Services
            .BuildServiceProvider();
        return await services.GetRequiredService<HealthCheckService>().CheckHealthAsync(Ct);
    }

    private static WorkspaceScanResultsReader CreateWorkspaceReader(
        IScanResultsQueryRunner runner, FakeTimeProvider clock)
    {
        var options = new ScanResultsOptions();
        return new WorkspaceScanResultsReader(new WorkspaceScanResultsReaderDependencies
        {
            Runner = runner,
            Builder = new ScanResultsQueryBuilder(options),
            Parser = new ScanResultsRowParser(),
            Options = options,
            Clock = clock,
            Logger = NullLogger<WorkspaceScanResultsReader>.Instance,
        });
    }

    private static void AssertSafe(HealthReportEntry entry, params string[] forbidden)
    {
        var text = $"{entry.Description} {string.Join(' ', entry.Data.Select(pair => $"{pair.Key}={pair.Value}"))}";
        foreach (var fragment in forbidden)
            Assert.DoesNotContain(fragment, text, StringComparison.Ordinal);
    }

    private sealed class CountingRunner : IScanResultsQueryRunner
    {
        public int Calls { get; private set; }

        public Task<LogsTable> RunAsync(ScanResultsQueryPlan plan, CancellationToken ct = default)
        {
            Calls++;
            return Task.FromResult(MonitorQueryModelFactory.LogsTable("test", [], []));
        }
    }
}
