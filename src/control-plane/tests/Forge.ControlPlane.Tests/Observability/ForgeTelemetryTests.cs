using System.Collections.Concurrent;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Text;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Mcp.Workflows;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using HotChocolate.Diagnostics;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using Moq;
using OpenTelemetry;
using OpenTelemetry.Metrics;
using OpenTelemetry.Trace;
using Xunit;

namespace Forge.ControlPlane.Tests.Observability;

/// <summary>
/// What reaches Azure Monitor. OpenTelemetry drops every source and meter it isn't told about, so:
///   1. The workflow spans and the ASP.NET Core 10, Hot Chocolate and MCP SDK instrumentation are registered.
///   2. GraphQL is traced per request, named after the operation, without per-field spans or documents.
///   3. A failed workflow says so on its span.
/// </summary>
public sealed class ForgeTelemetryTests
{
    public static TheoryData<string> RegisteredSources => Data(
        [ForgeTelemetry.WorkflowSourceName, ForgeTelemetry.McpSdkName, ForgeTelemetry.GraphQLSourceName, .. ForgeTelemetry.AspNetCoreSources]);

    public static TheoryData<string> RegisteredMeters => Data([ForgeTelemetry.McpSdkName, .. ForgeTelemetry.AspNetCoreMeters]);

    [Theory]
    [MemberData(nameof(RegisteredSources))]
    public void RegisteredSources_AreExported(string sourceName)
    {
        using var telemetry = TelemetryProviders();
        using var source = new ActivitySource(sourceName);

        Assert.True(source.HasListeners());
    }

    [Theory]
    [MemberData(nameof(RegisteredMeters))]
    public void RegisteredMeters_AreExported(string meterName)
    {
        using var telemetry = TelemetryProviders();
        using var meter = new Meter(meterName);

        Assert.True(meter.CreateCounter<long>("forge.test.probe").Enabled);
    }

    [Fact]
    public void OtherSourcesAndMeters_AreNot()
    {
        using var telemetry = TelemetryProviders();
        using var source = new ActivitySource("Forge.Test.Unregistered");
        using var meter = new Meter("Forge.Test.Unregistered");

        Assert.False(source.HasListeners());
        Assert.False(meter.CreateCounter<long>("forge.test.probe").Enabled);
    }

    [Fact]
    public async Task GraphQLRequest_IsTracedPerRequest_NotPerField()
    {
        var traceId = ActivityTraceId.CreateRandom();
        using var spans = new SpanRecorder(traceId, ForgeTelemetry.GraphQLSourceName, "Microsoft.AspNetCore");
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();
        using var request = new HttpRequestMessage(HttpMethod.Post, "/graphql")
        {
            Content = new StringContent(
                """{"query":"query CellInventory { cells { nodes { id region status } } }"}""", Encoding.UTF8, "application/json"),
        };
        request.Headers.Add("traceparent", $"00-{traceId}-{ActivitySpanId.CreateRandom()}-01");

        using var response = await client.SendAsync(request, TestContext.Current.CancellationToken);

        response.EnsureSuccessStatusCode();
        var graphQL = spans.From(ForgeTelemetry.GraphQLSourceName);
        Assert.Contains(graphQL, span => span.DisplayName == "query CellInventory");
        Assert.DoesNotContain(graphQL, span => span.GetTagItem("graphql.field.path") is not null);
    }

    [Fact]
    public void GraphQLSpans_LeaveDocumentsAndVariablesOut()
    {
        var options = new InstrumentationOptions();

        ForgeTelemetry.ConfigureGraphQL(options);

        Assert.False(options.IncludeDocument);
        Assert.False(options.RequestDetails.HasFlag(RequestDetails.Document));
        Assert.False(options.RequestDetails.HasFlag(RequestDetails.Variables));
        Assert.False(options.EnableResolveFieldValue);
    }

    [Fact]
    public async Task FailedWorkflow_MarksItsSpanFailed()
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Cosmos DB is unavailable"));
        using var spans = SpanRecorder.UnderNewTrace(ForgeTelemetry.WorkflowSourceName);

        var result = await HealthAuditWorkflow.Execute(
            cells.Object, Mock.Of<IPluginService>(), Mock.Of<IDrValidationService>(), EventHub(), NullLogger<HealthAuditWorkflow>.Instance,
            ct: TestContext.Current.CancellationToken);

        Assert.Equal("failed", result.Status);
        var span = Assert.Single(spans.From(ForgeTelemetry.WorkflowSourceName));
        Assert.Equal("workflow_health_audit", span.DisplayName);
        Assert.Equal(ActivityStatusCode.Error, span.Status);
        Assert.Equal(nameof(InvalidOperationException), span.StatusDescription);
        var exception = Assert.Single(span.Events, e => e.Name == "exception");
        Assert.Equal(typeof(InvalidOperationException).FullName, exception.Tags.Single(t => t.Key == "exception.type").Value);
    }

    [Fact]
    public async Task RejectedWorkflow_MarksItsSpanFailed()
    {
        using var spans = SpanRecorder.UnderNewTrace(ForgeTelemetry.WorkflowSourceName);

        var result = await PluginRolloutWorkflow.Execute(
            Mock.Of<ICellService>(), Mock.Of<IPluginService>(), EventHub(), NullLogger<PluginRolloutWorkflow>.Instance,
            partnerName: "litware", stage: "NoSuchStage",
            ct: TestContext.Current.CancellationToken);

        Assert.Equal("failed", result.Status);
        var span = Assert.Single(spans.From(ForgeTelemetry.WorkflowSourceName));
        Assert.Equal(ActivityStatusCode.Error, span.Status);
    }

    [Fact]
    public async Task SuccessfulWorkflow_LeavesItsSpanUnset()
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync(Array.Empty<Cell>());
        using var spans = SpanRecorder.UnderNewTrace(ForgeTelemetry.WorkflowSourceName);

        var result = await HealthAuditWorkflow.Execute(
            cells.Object, Mock.Of<IPluginService>(), Mock.Of<IDrValidationService>(), EventHub(), NullLogger<HealthAuditWorkflow>.Instance,
            ct: TestContext.Current.CancellationToken);

        Assert.Equal("succeeded", result.Status);
        Assert.Equal(ActivityStatusCode.Unset, Assert.Single(spans.From(ForgeTelemetry.WorkflowSourceName)).Status);
    }

    [Fact]
    public async Task IncidentResponse_TagsItsSpanWithTheIncident()
    {
        using var spans = SpanRecorder.UnderNewTrace(ForgeTelemetry.WorkflowSourceName);

        // The customer doesn't exist, so the workflow fails at its first step: the tag is set before any step runs.
        var result = await IncidentResponseWorkflow.Execute(
            Mock.Of<ICustomerService>(), Mock.Of<ICellService>(), Mock.Of<IRecoveryService>(), EventHub(), NullLogger<IncidentResponseWorkflow>.Instance,
            incidentId: "INC-7", customerId: "cust-nobody", region: "eastus2", ct: TestContext.Current.CancellationToken);

        Assert.Equal("failed", result.Status);
        var span = Assert.Single(spans.From(ForgeTelemetry.WorkflowSourceName));
        Assert.Equal("workflow_incident_response", span.DisplayName);
        Assert.Equal("INC-7", span.GetTagItem("incident.id"));
    }

    [Fact]
    public async Task DrDrill_TagsItsSpanWithTheSourceCell_OnceItHasFoundIt()
    {
        var source = new Cell
        {
            Id = "cell-src-01",
            CustomerId = "cust-1",
            Type = CellType.RecoveryTwinPersistent,
            Status = CellStatus.Active,
            Region = "westus3",
            Size = "standard",
        };
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.GetByIdAsync(source.Id, It.IsAny<CancellationToken>())).ReturnsAsync(source);
        cells.Setup(c => c.CreateAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CellType>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Cosmos DB is unavailable"));
        using var spans = SpanRecorder.UnderNewTrace(ForgeTelemetry.WorkflowSourceName);

        var result = await DrValidationDrillWorkflow.Execute(
            cells.Object, Mock.Of<IDrValidationService>(), EventHub(), NullLogger<DrValidationDrillWorkflow>.Instance,
            cellId: source.Id, region: "eastus2", customerId: source.CustomerId, ct: TestContext.Current.CancellationToken);

        Assert.Equal("failed", result.Status);
        var span = Assert.Single(spans.From(ForgeTelemetry.WorkflowSourceName));
        Assert.Equal("workflow_dr_drill", span.DisplayName);
        Assert.Equal(source.Id, span.GetTagItem("cell.id"));
    }

    // In the app Azure Monitor supplies the exporters; without a reader the SDK enables no instruments.
    private static ServiceProvider TelemetryProviders()
    {
        var services = new ServiceCollection();
        services.AddLogging();
        services.AddOpenTelemetry()
            .AddForgeInstrumentation()
            .WithMetrics(metrics => metrics.AddReader(new BaseExportingMetricReader(new DiscardingExporter())));
        var provider = services.BuildServiceProvider();
        _ = provider.GetRequiredService<TracerProvider>();
        _ = provider.GetRequiredService<MeterProvider>();
        return provider;
    }

    private static ForgeEventHub EventHub() =>
        new(Options.Create(new ForgeEventHubOptions()), NullLogger<ForgeEventHub>.Instance, TimeProvider.System);

    private static TheoryData<string> Data(IEnumerable<string> values)
    {
        var data = new TheoryData<string>();
        foreach (var value in values)
        {
            data.Add(value);
        }

        return data;
    }

    private sealed class DiscardingExporter : BaseExporter<Metric>
    {
        public override ExportResult Export(in Batch<Metric> batch) => ExportResult.Success;
    }

    /// <summary>
    /// Records the spans of one trace, so tests running in parallel can't add to them. A workflow
    /// called directly joins the trace of a parent span started here; an HTTP request joins it
    /// through its traceparent header.
    /// </summary>
    private sealed class SpanRecorder : IDisposable
    {
        // Matched by name: creating TestSource asks this listener about it while the field is still null.
        private const string TestSourceName = "Forge.ControlPlane.Tests";
        private static readonly ActivitySource TestSource = new(TestSourceName);

        private readonly ConcurrentQueue<Activity> _stopped = new();
        private readonly ActivityListener _listener;
        private Activity? _parent;

        public SpanRecorder(ActivityTraceId traceId, params string[] sourceNames)
        {
            _listener = new ActivityListener
            {
                ShouldListenTo = source => source.Name == TestSourceName || sourceNames.Contains(source.Name),
                Sample = (ref ActivityCreationOptions<ActivityContext> _) => ActivitySamplingResult.AllDataAndRecorded,
                ActivityStopped = activity =>
                {
                    if (activity.TraceId == traceId && activity.Source.Name != TestSourceName)
                    {
                        _stopped.Enqueue(activity);
                    }
                },
            };
            ActivitySource.AddActivityListener(_listener);
        }

        public static SpanRecorder UnderNewTrace(params string[] sourceNames)
        {
            var traceId = ActivityTraceId.CreateRandom();
            var recorder = new SpanRecorder(traceId, sourceNames);
            recorder._parent = TestSource.StartActivity(
                "test", ActivityKind.Internal, new ActivityContext(traceId, ActivitySpanId.CreateRandom(), ActivityTraceFlags.Recorded));
            return recorder;
        }

        public List<Activity> From(string sourceName) =>
            _stopped.Where(span => span.Source.Name == sourceName).ToList();

        public void Dispose()
        {
            _parent?.Dispose();
            _listener.Dispose();
        }
    }
}
