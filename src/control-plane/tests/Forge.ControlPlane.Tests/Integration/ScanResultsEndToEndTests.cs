using Bunit;
using System.Collections.Concurrent;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Azure;
using Azure.Core;
using Azure.Monitor.Query;
using Azure.Monitor.Query.Models;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Forge.ControlPlane.Tests.Mcp;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Logging;
using Microsoft.FluentUI.AspNetCore.Components;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Integration;

public sealed class ScanResultsEndToEndTests
{
    private const string WorkspaceId = "00000000-0000-0000-0000-000000000012";
    private const string CellId = "vtwin-dev-001";
    private const string ValidationId = "val-20260418-abc";
    private const string ModuleId = "defender-posture";
    private const string UnavailableMessage = "Recorded drill results can't be read from the workspace (service-error).";
    private const int BaselineToolCount = 63;
    private static CancellationToken Ct => Xunit.TestContext.Current.CancellationToken;

    [Fact]
    public async Task WorkspaceResultsReachMcpGraphQlAndPagesWithoutExposingRowText()
    {
        var canary = "CANARY-" + Guid.NewGuid().ToString("N");
        var logs = new ExceptionCapturingLoggerProvider();
        var queryClient = new FakeLogsQueryClient(CreateRow(canary));
        await using var factory = CreateWorkspaceHost(queryClient, logs);
        var token = TestIdentityProvider.CreateToken(ForgeRoles.PlatformAdmin);
        await using var mcp = await McpTestClient.ConnectAsync(factory, token);
        using var http = AuthorizedClient(factory, token);

        var toolOutputs = new List<string>();
        var history = await CallToolAsync(mcp, "dr_history", new Dictionary<string, object?>
        {
            ["cellId"] = CellId,
            ["limit"] = 100,
        });
        Assert.NotEqual(true, history.IsError);
        toolOutputs.Add(ToolText(history));
        Assert.Contains(ValidationId, ToolText(history), StringComparison.Ordinal);

        foreach (var tool in new[] { "dr_status", "dr_confidence", "dr_scan_coverage" })
        {
            var response = await CallToolAsync(mcp, tool, new Dictionary<string, object?> { ["operationId"] = ValidationId });
            Assert.NotEqual(true, response.IsError);
            toolOutputs.Add(ToolText(response));
            Assert.Contains(ValidationId, ToolText(response), StringComparison.Ordinal);
        }
        Assert.Contains(ModuleId, toolOutputs[^1], StringComparison.Ordinal);

        var fieldOutputs = new List<string>();
        var drHistory = await PostGraphQlAsync(http,
            $$"""{ drHistory(cellId: "{{CellId}}", limit: 100) { nodes { id operationType confidenceResult { confidenceScore } scanCoverage { operationId modules { id } } } } }""");
        fieldOutputs.Add(drHistory);
        fieldOutputs.Add(await PostGraphQlAsync(http,
            $$"""{ operationStatus(operationId: "{{ValidationId}}") { id operationType confidenceResult { confidenceScore } scanCoverage { operationId modules { id } } } }"""));
        fieldOutputs.Add(await PostGraphQlAsync(http,
            $$"""{ drConfidence(operationId: "{{ValidationId}}") { operationId confidenceScore findings } }"""));
        fieldOutputs.Add(await PostGraphQlAsync(http,
            $$"""{ drScanCoverage(operationId: "{{ValidationId}}") { operationId cellType overall modules { id state fraction reason } } }"""));
        Assert.Contains(ValidationId, drHistory, StringComparison.Ordinal);
        Assert.Contains(RecordedDrillMapper.RecordedOperationType, drHistory, StringComparison.Ordinal);
        Assert.All(fieldOutputs, output => Assert.Contains(ValidationId, output, StringComparison.Ordinal));
        Assert.Contains(ModuleId, fieldOutputs[3], StringComparison.Ordinal);

        using var pages = CreatePageContext(factory.Services);
        pages.Render<FluentTooltipProvider>();
        var reports = pages.Render<DrReports>();
        reports.WaitForAssertion(() =>
        {
            Assert.Contains(ValidationId, reports.Markup, StringComparison.Ordinal);
            Assert.Contains("Workspace results", reports.Markup, StringComparison.Ordinal);
            Assert.Contains("Recorded", reports.Markup, StringComparison.Ordinal);
        }, TimeSpan.FromSeconds(10));
        var operations = pages.Render<Operations>();
        operations.WaitForAssertion(
            () => Assert.Contains(ValidationId, operations.Markup, StringComparison.Ordinal),
            TimeSpan.FromSeconds(10));

        var reader = factory.Services.GetRequiredService<IScanResultsReader>();
        var probe = await reader.ProbeAsync(Ct);
        Assert.Equal(ScanResultsState.Ok, probe.State);

        var platformCapabilities = await CallToolAsync(mcp, "platform_capabilities");
        Assert.NotEqual(true, platformCapabilities.IsError);
        using (var capabilityJson = JsonDocument.Parse(ToolText(platformCapabilities)))
        {
            Assert.Equal(BaselineToolCount, capabilityJson.RootElement.GetProperty("totalTools").GetInt32());
        }

        var goldenQueries = ReadGoldenQueries();
        Assert.Contains(goldenQueries["list.kql"], queryClient.Queries, StringComparer.Ordinal);
        Assert.Contains(goldenQueries["list-cell.kql"], queryClient.Queries, StringComparer.Ordinal);
        Assert.Contains(goldenQueries["detail.kql"], queryClient.Queries, StringComparer.Ordinal);
        Assert.Contains(goldenQueries["probe.kql"], queryClient.Queries, StringComparer.Ordinal);

        var allOutput = string.Join('\n', toolOutputs.Concat(fieldOutputs).Append(reports.Markup).Append(operations.Markup)
            .Append(ToolText(platformCapabilities)));
        Assert.DoesNotContain(canary, allOutput, StringComparison.Ordinal);
        AssertNoCanaryInLogs(canary, logs);
    }

    [Fact]
    public async Task WorkspaceFailureUsesUnavailableContractsForToolsGraphQlAndPages()
    {
        var canary = "CANARY-" + Guid.NewGuid().ToString("N");
        var logs = new ExceptionCapturingLoggerProvider();
        var queryClient = new FakeLogsQueryClient(CreateRow(canary))
        {
            Failure = new RequestFailedException(503, $"private workspace detail {canary}"),
        };
        await using var factory = CreateWorkspaceHost(queryClient, logs);
        var token = TestIdentityProvider.CreateToken(ForgeRoles.PlatformAdmin);
        await using var mcp = await McpTestClient.ConnectAsync(factory, token);
        using var http = AuthorizedClient(factory, token);

        var tool = await CallToolAsync(mcp, "dr_status", new Dictionary<string, object?> { ["operationId"] = ValidationId });
        Assert.True(tool.IsError);
        Assert.Equal($"UNAVAILABLE: {UnavailableMessage}", ToolText(tool));

        var graphQl = await PostGraphQlAsync(http,
            $$"""{ drConfidence(operationId: "{{ValidationId}}") { operationId confidenceScore } }""");
        using (var graphQlJson = JsonDocument.Parse(graphQl))
        {
            var error = Assert.Single(graphQlJson.RootElement.GetProperty("errors").EnumerateArray());
            Assert.Equal(UnavailableMessage, error.GetProperty("message").GetString());
            Assert.Equal("UNAVAILABLE", error.GetProperty("extensions").GetProperty("code").GetString());
        }

        Assert.Equal(ScanResultsSources.Workspace, factory.Services.GetRequiredService<IScanResultsReader>().Source);
        var dependencyException = await Assert.ThrowsAsync<DependencyUnavailableException>(() =>
            factory.Services.GetRequiredService<IDrValidationService>().ListAllAsync("dr-validation", Ct));
        Assert.DoesNotContain(canary, dependencyException.ToString(), StringComparison.Ordinal);
        using var pages = CreatePageContext(factory.Services);
        pages.Render<FluentTooltipProvider>();
        var reports = pages.Render<DrReports>();
        reports.WaitForAssertion(
            () => Assert.Contains("Error loading DR reports", reports.Markup, StringComparison.Ordinal),
            TimeSpan.FromSeconds(10));
        var operations = pages.Render<Operations>();
        operations.WaitForAssertion(
            () => Assert.Contains("Error loading operations", operations.Markup, StringComparison.Ordinal),
            TimeSpan.FromSeconds(10));
        Assert.DoesNotContain(canary, ToolText(tool), StringComparison.Ordinal);
        Assert.DoesNotContain(canary, graphQl, StringComparison.Ordinal);
        Assert.DoesNotContain(canary, reports.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain(canary, operations.Markup, StringComparison.Ordinal);
        AssertNoCanaryInLogs(canary, logs);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task DemoAndUnconfiguredHostsKeepRecordedResultsOutAndCreateNoLogsClient(bool demoMode)
    {
        await using var factory = demoMode
            ? TestHosts.Create("Staging", demoMode: true)
            : TestHosts.RealDeployment();

        Assert.Null(factory.Services.GetService<LogsQueryClient>());
        var drService = factory.Services.GetRequiredService<IDrValidationService>();
        var operations = await drService
            .ListAllAsync(RecordedDrillMapper.RecordedOperationType, Ct);
        Assert.Empty(operations);

        using var pages = CreatePageContext(factory.Services);
        pages.Render<FluentTooltipProvider>();
        var reports = pages.Render<DrReports>();
        reports.WaitForAssertion(() =>
        {
            Assert.DoesNotContain(ValidationId, reports.Markup, StringComparison.Ordinal);
            Assert.Contains(demoMode ? "Demo data" : "Not configured", reports.Markup, StringComparison.Ordinal);
            if (!demoMode)
            {
                Assert.Contains("Recorded drill results aren't configured.", reports.Markup, StringComparison.Ordinal);
            }
        }, TimeSpan.FromSeconds(10));

        var operationsPage = pages.Render<Operations>();
        operationsPage.WaitForAssertion(() =>
            Assert.DoesNotContain(ValidationId, operationsPage.Markup, StringComparison.Ordinal),
            TimeSpan.FromSeconds(10));
    }

    private static void AssertNoCanaryInLogs(string canary, ExceptionCapturingLoggerProvider logs)
    {
        foreach (var entry in logs.Entries)
        {
            Assert.DoesNotContain(canary, entry.Message, StringComparison.Ordinal);
            if (entry.Exception is not null)
            {
                Assert.DoesNotContain(canary, entry.Exception.ToString(), StringComparison.Ordinal);
            }
        }
    }

    private static WebApplicationFactory<Program> CreateWorkspaceHost(FakeLogsQueryClient client, ExceptionCapturingLoggerProvider logs) =>
        TestHosts.RealDeploymentSignedIn(ForgeRoles.PlatformAdmin).WithWebHostBuilder(builder =>
        {
            builder.UseSetting("ScanResults:WorkspaceId", WorkspaceId);
            builder.ConfigureLogging(logging => logging.AddProvider(logs));
            builder.ConfigureTestServices(services =>
            {
                services.RemoveAll<LogsQueryClient>();
                services.AddSingleton<LogsQueryClient>(client);
            });
        });

    private static HttpClient AuthorizedClient(WebApplicationFactory<Program> factory, string token)
    {
        var http = factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return http;
    }

    private static ValueTask<CallToolResult> CallToolAsync(
        McpClient client,
        string tool,
        Dictionary<string, object?>? arguments = null) =>
        client.CallToolAsync(tool, arguments ?? new Dictionary<string, object?>(), cancellationToken: Ct);

    private static string ToolText(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));

    private static async Task<string> PostGraphQlAsync(HttpClient client, string query)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query }), Encoding.UTF8, "application/json");
        using var response = await client.PostAsync("/graphql", content, Ct);
        var body = await response.Content.ReadAsStringAsync(Ct);
        Assert.True(response.IsSuccessStatusCode, $"POST /graphql returned {(int)response.StatusCode}: {body}");
        return body;
    }

    private static RealPagesContext CreatePageContext(IServiceProvider appServices)
    {
        var pages = new RealPagesContext();
        pages.UseHostServices(
            appServices.GetRequiredService<IDrValidationService>(),
            appServices.GetRequiredService<IScanResultsReader>());
        return pages;
    }

    private static string RepoRoot()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null && !Directory.Exists(Path.Combine(directory.FullName, ".git"))
            && !File.Exists(Path.Combine(directory.FullName, ".git")))
        {
            directory = directory.Parent;
        }

        return directory?.FullName ?? throw new InvalidOperationException("Repository root not found.");
    }

    private static Dictionary<string, string> ReadGoldenQueries()
    {
        var folder = Path.Combine(RepoRoot(), "tests", "fixtures", "scan-results", "queries");
        return new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["list.kql"] = File.ReadAllText(Path.Combine(folder, "list.kql")),
            ["list-cell.kql"] = File.ReadAllText(Path.Combine(folder, "list-cell.kql")),
            ["detail.kql"] = File.ReadAllText(Path.Combine(folder, "detail.kql")),
            ["probe.kql"] = File.ReadAllText(Path.Combine(folder, "probe.kql")),
        };
    }

    private static LogsTable CreateRow(string canary)
    {
        var row = JsonNode.Parse("""
            {
              "TimeGenerated":"2026-10-22T09:30:00Z",
              "CellId":"cell-e2e-001",
              "CustomerId":"customer-e2e-001",
              "ValidationId":"val-e2e-001",
              "OverallResult":"pass",
              "RTOActualSeconds":2700,
              "RTOTargetSeconds":3600,
              "RPOActualSeconds":600,
              "RPOTargetSeconds":900,
              "RTOMet":true,
              "RPOMet":true,
              "SmokeTestResults":[],
              "ConfidenceScore":88,
              "DataHealthScore":92,
              "InfraHealthScore":85,
              "RecoveryHealthScore":90,
              "SecurityHealthScore":81,
              "ValidationSchedule":"",
              "ManifestVersion":"",
              "PipelineRunId":"",
              "ScanEngineResults":null
            }
            """)!.AsObject();
        row["CellId"] = CellId;
        row["ValidationId"] = ValidationId;
        row["SmokeTestResults"] = JsonSerializer.SerializeToNode(new[]
        {
            new { result = "pass", testName = canary, errorMessage = canary },
        });
        row["ValidationSchedule"] = canary;
        row["ManifestVersion"] = canary;
        row["PipelineRunId"] = canary;
        row["ScanEngineResults"] = JsonSerializer.SerializeToNode(new
        {
            schemaVersion = 1,
            cellType = "validation-twin",
            modules = new[]
            {
                new
                {
                    id = ModuleId,
                    version = "1.0.0",
                    mode = "gate",
                    required = true,
                    coverage = new { state = "partial", reason = canary, fraction = 0.5 },
                    findingCounts = new { critical = 0, high = 0, medium = 1, low = 0, info = 0 },
                    extra = canary,
                },
            },
            extra = canary,
        });
        row["UnknownFreeText"] = canary;

        var columns = row.Select(pair => MonitorQueryModelFactory.LogsTableColumn(pair.Key, ColumnType(pair.Key))).ToArray();
        var values = row.Select(pair => ColumnValue(pair.Key, pair.Value)).ToArray();
        var tableRow = MonitorQueryModelFactory.LogsTableRow(columns, values);
        return MonitorQueryModelFactory.LogsTable("BCDRValidationResult_CL", columns, [tableRow]);
    }

    private static LogsColumnType ColumnType(string name) => name switch
    {
        "TimeGenerated" => LogsColumnType.Datetime,
        "SmokeTestResults" or "ScanEngineResults" => LogsColumnType.Dynamic,
        "RTOMet" or "RPOMet" => LogsColumnType.Bool,
        "RTOActualSeconds" or "RTOTargetSeconds" or "RPOActualSeconds" or "RPOTargetSeconds" or
            "ConfidenceScore" or "DataHealthScore" or "InfraHealthScore" or "RecoveryHealthScore" or "SecurityHealthScore" => LogsColumnType.Int,
        _ => LogsColumnType.String,
    };

    private static object ColumnValue(string name, JsonNode? node)
    {
        if (node is null) return null!;
        if (name == "TimeGenerated") return DateTimeOffset.Parse(node.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture);
        if (name is "SmokeTestResults" or "ScanEngineResults") return JsonSerializer.Serialize(node);
        return JsonSerializer.SerializeToElement(node);
    }

    private sealed class FakeLogsQueryClient(LogsTable table) : LogsQueryClient
    {
        public Exception? Failure { get; init; }
        public List<string> Queries { get; } = [];

        public override Task<Response<LogsQueryResult>> QueryWorkspaceAsync(
            string workspaceId,
            string query,
            QueryTimeRange timeRange,
            LogsQueryOptions options,
            CancellationToken cancellationToken = default)
        {
            Assert.Equal(WorkspaceId, workspaceId);
            Queries.Add(query);
            if (Failure is not null) throw Failure;

            var noErrors = BinaryData.FromString("null");
            var result = MonitorQueryModelFactory.LogsQueryResult([table], noErrors, noErrors, noErrors);
            return Task.FromResult(Response.FromValue(result, Mock.Of<Response>()));
        }
    }

    private sealed class RealPagesContext : PageTestBase
    {
        public void UseHostServices(IDrValidationService drService, IScanResultsReader reader)
        {
            Services.RemoveAll<IDrValidationService>();
            Services.AddSingleton(drService);
            Services.RemoveAll<IScanResultsReader>();
            Services.AddSingleton(reader);
        }
    }

    private sealed class ExceptionCapturingLoggerProvider : ILoggerProvider
    {
        private readonly ConcurrentQueue<CapturedLogEntry> _entries = new();

        public IReadOnlyCollection<CapturedLogEntry> Entries => _entries.ToArray();

        public ILogger CreateLogger(string categoryName) => new CapturingLogger(categoryName, _entries);

        public void Dispose()
        {
        }

        private sealed class CapturingLogger(string category, ConcurrentQueue<CapturedLogEntry> entries) : ILogger
        {
            public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

            public bool IsEnabled(LogLevel logLevel) => true;

            public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter) =>
                entries.Enqueue(new CapturedLogEntry(category, logLevel, formatter(state, exception), exception));
        }
    }

    private sealed record CapturedLogEntry(string Category, LogLevel Level, string Message, Exception? Exception);
}