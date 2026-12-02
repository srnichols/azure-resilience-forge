using System.Collections.Concurrent;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Azure.Monitor.Query.Models;
using Bunit;
using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Forge.ControlPlane.Tests.Mcp;
using Forge.ControlPlane.Tests.Pages;
using Forge.ControlPlane.Tests.Services;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;
using Microsoft.FluentUI.AspNetCore.Components;
using ModelContextProtocol;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using Xunit;

namespace Forge.ControlPlane.Tests.Integration;

public sealed class StageSurfaceHost : IAsyncLifetime
{
    private WebApplicationFactory<Program>? _factory;

    public McpClient Client { get; private set; } = null!;

    public HttpClient Http { get; private set; } = null!;

    public IServiceProvider Services => _factory!.Services;

    public async ValueTask InitializeAsync()
    {
        _factory = TestHosts.Create("Staging", demoMode: true).WithWebHostBuilder(builder =>
        {
            builder.ConfigureTestServices(services =>
            {
                var scanCatalog = new ScanCatalogService(StageFixtures.ScanEngines);
                var stageCatalog = new StageModuleCatalogService(StageFixtures.StageModules, scanCatalog);
                var profiles = new StageProfileResolver(stageCatalog, scanCatalog);
                var resolver = new ScenarioResolver(stageCatalog, profiles);

                services.RemoveAll<IStageModuleCatalogService>();
                services.AddSingleton<IStageModuleCatalogService>(stageCatalog);
                services.RemoveAll<StageProfileResolver>();
                services.AddSingleton(profiles);
                services.RemoveAll<ScenarioResolver>();
                services.AddSingleton(resolver);
                services.RemoveAll<IScenarioService>();
                services.AddSingleton<IScenarioService>(serviceProvider => new ScenarioService(
                    StageSourceCatalog.Scenarios,
                    stageCatalog,
                    resolver,
                    profiles,
                    serviceProvider.GetRequiredService<IManifestService>));
            });
        });
        Client = await McpTestClient.ConnectAsync(_factory, token: null);
        Http = _factory.CreateClient();
    }

    public async ValueTask DisposeAsync()
    {
        Http.Dispose();
        if (Client is not null)
        {
            await Client.DisposeAsync();
        }

        if (_factory is not null)
        {
            await _factory.DisposeAsync();
        }
    }
}

public sealed class StageSurfaceEndToEndTests(StageSurfaceHost host) : IClassFixture<StageSurfaceHost>
{
    private const int BootstrapToolCount = 55;

    private static readonly string[] SurfaceToolNames =
    [
        "stage_module_list",
        "stage_module_get",
        "stage_profile_resolve",
        "scenario_list",
        "scenario_resolve",
        "protection_posture_get",
        "dr_run_evidence",
        "dr_recoverability_list",
    ];

    private static readonly string[] PagedSurfaceToolNames =
    [
        "stage_module_list",
        "stage_profile_resolve",
        "scenario_list",
        "scenario_resolve",
        "dr_run_evidence",
        "dr_recoverability_list",
    ];

    private static readonly string[] ScanToolNames =
    [
        "scan_module_get",
        "scan_module_list",
        "scan_profile_resolve",
    ];

    private static readonly Dictionary<string, string> BootstrapScanToolDescriptions = new(StringComparer.Ordinal)
        {
            ["scan_module_list"] = "List the scan modules of the catalog one page at a time, ordered by id, optionally filtered by priority, class or status. Each item says what the module is, its priority, class and status, and what it does by default in each CELL type. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when a filter isn't one of its values, when limit is outside 1 to 100 or when cursor isn't a nextCursor",
            ["scan_module_get"] = "Get one scan module by id, with everything its descriptor says: its options and the schema each option is checked against, prerequisites, egress hosts, identity roles, billing and the ids of the documentation surfaces it affects. Fails with NOT_FOUND when no scan module has that id",
            ["scan_profile_resolve"] = "Resolve the scan profile of a CELL type: one entry for every scan module with whether it is enabled, its mode (gate, advisory), whether incomplete coverage of it fails the stage (required), its options, whether the entry is a default or an override, and whether it will run. A module will run when it is switched on and its descriptor names an implementation script; otherwise skipReason is disabled (switched off, which wins when both apply) or not-implemented (switched on, no script named). Pass manifestId to lay the scan entries of that manifest's spec.modules over the defaults. The profile never says that a prerequisite is met: live prerequisites and the script file are checked when a drill runs, so a module that will run can still be skipped then. Nothing is sent to Azure. Fails with VALIDATION when cellType isn't one of the CELL types or the manifest's spec.modules breaks a rule, and with NOT_FOUND when no manifest has that id",
        };

    private static readonly IReadOnlyDictionary<string, string> BootstrapQueryHashes =
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["list.kql"] = "C7BDE05131F6C609E3D200ECF2AD22531B9067CF8A5AACC180CB046B26BAB3A6",
            ["list-cell.kql"] = "81D36CD650B630B94D91A293CC9FFBCD72BDC68942B82705D7C87DB30D0CEEDD",
            ["detail.kql"] = "19F72307F2DEAD122418C69277E75978E62B47625889E2FB3D31DB7A7F300DFD",
            ["probe.kql"] = "F72785AABB073717CAE3E41A8D97DAC31E8462746B63E247A1BF7A77AE9D3D55",
        };

    private static CancellationToken Ct => Xunit.TestContext.Current.CancellationToken;

    private IStageModuleCatalogService Catalog => host.Services.GetRequiredService<IStageModuleCatalogService>();

    private IScenarioService Scenarios => host.Services.GetRequiredService<IScenarioService>();

    private IStageResultsService Results => host.Services.GetRequiredService<IStageResultsService>();

    [Fact]
    public async Task DemoHost_ExposesEveryStageAndScenarioToolAsReadOnlyAndPagedWhereRequired()
    {
        var served = (await host.Client.ListToolsAsync(cancellationToken: Ct))
            .ToDictionary(tool => tool.Name, StringComparer.Ordinal);

        Assert.All(SurfaceToolNames, name =>
        {
            Assert.True(served.ContainsKey(name), $"tools/list does not hold {name}");
            Assert.True(served[name].ProtocolTool.Annotations?.ReadOnlyHint, $"{name} must be read-only");
        });
        Assert.All(PagedSurfaceToolNames, name =>
        {
            var properties = served[name].ProtocolTool.InputSchema.GetProperty("properties");
            Assert.True(properties.TryGetProperty("limit", out _), $"{name} must advertise limit");
            Assert.True(properties.TryGetProperty("cursor", out _), $"{name} must advertise cursor");
        });
    }

    [Fact]
    public async Task DemoHost_AllEightToolsMatchTheRealServicesAndWalkEveryPage()
    {
        var expectedModules = (await Catalog.ListAsync(ct: Ct)).OrderBy(module => module.Id, StringComparer.Ordinal).ToList();
        var modulePages = await WalkMcpAsync(host.Client, "stage_module_list", [], limit: 1);
        Assert.Equal(expectedModules.Select(module => module.Id), modulePages.Select(Id));
        for (var index = 0; index < expectedModules.Count; index++)
        {
            AssertSame($"stage module {expectedModules[index].Id}", ToNode(expectedModules[index]), JsonNode.Parse(modulePages[index].GetRawText()));
        }

        foreach (var module in expectedModules)
        {
            var detail = await CallMcpAsync(host.Client, "stage_module_get", new() { ["stageModuleId"] = module.Id });
            AssertSame($"stage_module_get {module.Id}", ToNode(StageModuleView.From(await Catalog.GetAsync(module.Id, Ct))), JsonNode.Parse(detail.GetRawText()));
        }

        foreach (var cellType in ScanCellTypes.All)
        {
            foreach (var stage in StageNames.All)
            {
                var expectedRows = (await Scenarios.ResolveStageProfileAsync(cellType, stage, ct: Ct)).OrderBy(row => row.Id, StringComparer.Ordinal).ToList();
                var actualRows = await WalkMcpAsync(host.Client, "stage_profile_resolve", new()
                {
                    ["cellType"] = cellType,
                    ["stage"] = stage,
                }, limit: 2);
                Assert.Equal(expectedRows.Select(row => row.Id), actualRows.Select(Id));
                for (var index = 0; index < expectedRows.Count; index++)
                {
                    AssertSame($"profile {cellType}/{stage}/{expectedRows[index].Id}", ToNode(expectedRows[index]), JsonNode.Parse(actualRows[index].GetRawText()));
                }
            }
        }

        var expectedScenarios = (await Scenarios.ListAsync(Ct)).OrderBy(scenario => scenario.Id, StringComparer.Ordinal).ToList();
        var scenarios = await WalkMcpAsync(host.Client, "scenario_list", [], limit: 1);
        Assert.Equal(5, scenarios.Count);
        Assert.Equal(expectedScenarios.Select(scenario => scenario.Id), scenarios.Select(Id));
        for (var index = 0; index < expectedScenarios.Count; index++)
        {
            AssertSame($"scenario {expectedScenarios[index].Id}", ToNode(expectedScenarios[index]), JsonNode.Parse(scenarios[index].GetRawText()));
        }

        foreach (var scenario in expectedScenarios)
        {
            foreach (var cellType in ScanCellTypes.All)
            {
                var arguments = new Dictionary<string, object?>
                {
                    ["scenarioId"] = scenario.Id,
                    ["cellType"] = cellType,
                };
                var first = await CallMcpAsync(host.Client, "scenario_resolve", new(arguments) { ["limit"] = 7 });
                var rows = await WalkMcpAsync(host.Client, "scenario_resolve", arguments, limit: 7, nestedPage: "rows");
                var golden = ReadJson(Path.Combine(StageFixtures.Expected, $"scenario.{scenario.Id}.{cellType}.empty.json"));

                AssertScenarioReply(scenario.Id, cellType, golden, first, rows);
            }
        }

        var postureCells = new List<string>();
        foreach (var operation in DemoOperations())
        {
            var posture = await Results.GetProtectionPostureAsync(operation.CellId, Ct);
            var answer = await CallMcpAsync(host.Client, "protection_posture_get", new() { ["cellId"] = operation.CellId });
            Assert.Equal(ScanResultsSources.Demo, Text(answer, "dataSource"));
            var expectedPosture = WithoutSampleClock(ToNode(posture));
            var actualPosture = WithoutSampleClock(JsonNode.Parse(answer.GetRawText()));
            AssertSame($"posture {operation.CellId}", expectedPosture, actualPosture);
            if (posture.Posture is not null)
            {
                postureCells.Add(operation.CellId);
            }
        }
        Assert.NotEmpty(postureCells);

        var evidenceSample = new DemoStageSamples().Drills(DateTimeOffset.UtcNow).First(sample => sample.Modules.Length > 1);
        var evidence = await CallMcpAsync(host.Client, "dr_run_evidence", new()
        {
            ["operationId"] = evidenceSample.Drill.ValidationId,
            ["limit"] = 1,
        });
        var evidenceModules = await WalkMcpAsync(host.Client, "dr_run_evidence", new()
        {
            ["operationId"] = evidenceSample.Drill.ValidationId,
        }, limit: 1, nestedPage: "modules");
        Assert.Equal(ScanResultsSources.Demo, Text(evidence, "dataSource"));
        Assert.Equal(evidenceSample.Drill.ConfidenceScore, evidence.GetProperty("score").GetInt32());
        Assert.Equal(evidenceSample.Rto!.ValueSeconds, evidence.GetProperty("rto").GetProperty("valueSeconds").GetInt32());
        Assert.Equal(evidenceSample.Rpo!.ValueSeconds, evidence.GetProperty("rpo").GetProperty("valueSeconds").GetInt32());
        Assert.Equal(evidenceSample.Modules.Select(module => (module.Stage, module.Id)).OrderBy(item => StageNames.OrderOf(item.Stage)).ThenBy(item => item.Id, StringComparer.Ordinal),
            evidenceModules.Select(module => (Text(module, "stage"), Id(module))));

        var expectedRecoverability = (await Results.ListRecoverabilityAsync(ct: Ct)).Items.OrderBy(row => row.Id, StringComparer.Ordinal).ToList();
        var recoverability = await WalkMcpAsync(host.Client, "dr_recoverability_list", [], limit: 2);
        Assert.Equal(expectedRecoverability.Select(row => row.Id), recoverability.Select(Id));
        Assert.All(recoverability, row => Assert.Equal(ScanResultsSources.Demo, Text(row, "dataSource")));
        Assert.Contains(recoverability, row => Text(row, "kind") == RecoverabilityKinds.Workload && Text(row, "name").Contains("(sample)", StringComparison.Ordinal));
    }

    [Fact]
    public async Task DemoHost_AllSevenGraphQlFieldsMatchTheToolDataAndWalkTheirConnections()
    {
        var moduleIds = await WalkMcpAsync(host.Client, "stage_module_list", [], limit: 3);
        var graphModuleIds = await WalkGraphQlAsync(host.Http, "stageModules", selection: "id", baseArguments: null);
        Assert.Equal(moduleIds.Select(Id), graphModuleIds.Select(Id));

        var moduleId = Id(moduleIds[0]);
        var toolModule = await CallMcpAsync(host.Client, "stage_module_get", new() { ["stageModuleId"] = moduleId });
        var graphModule = Data(await PostGraphQlAsync(host.Http,
            $$"""{ stageModule(id: "{{moduleId}}") { id displayName stage class maturity status } }"""), "stageModule");
        AssertModuleSummary(toolModule, graphModule);

        foreach (var cellType in ScanCellTypes.All)
        {
            var arguments = new Dictionary<string, object?> { ["cellType"] = cellType, ["stage"] = ScoreStages.Protect };
            var toolProfile = await WalkMcpAsync(host.Client, "stage_profile_resolve", arguments, limit: 2);
            var graphProfile = await WalkGraphQlAsync(host.Http, "stageProfile",
                "id stage enabled mode required source reason class recommended weight",
                $"cellType: \"{cellType}\", stage: \"{ScoreStages.Protect}\"");
            Assert.Equal(toolProfile.Select(Id), graphProfile.Select(Id));
            Assert.All(toolProfile.Zip(graphProfile), pair => AssertProfileRow(pair.First, pair.Second));
        }

        var toolScenarios = await WalkMcpAsync(host.Client, "scenario_list", [], limit: 1);
        var graphScenarios = await WalkGraphQlAsync(host.Http, "scenarios", "id title purpose appliesTo moduleCount");
        Assert.Equal(toolScenarios.Select(Id), graphScenarios.Select(Id));
        Assert.All(toolScenarios.Zip(graphScenarios), pair =>
        {
            Assert.Equal(Text(pair.First, "title"), Text(pair.Second, "title"));
            Assert.Equal(Text(pair.First, "purpose"), Text(pair.Second, "purpose"));
            Assert.Equal(pair.First.GetProperty("moduleCount").GetInt32(), pair.Second.GetProperty("moduleCount").GetInt32());
        });

        var postureCell = DemoOperations().Select(operation => operation.CellId).Distinct(StringComparer.Ordinal)
            .First(candidate => Results.GetProtectionPostureAsync(candidate, Ct).GetAwaiter().GetResult().Posture is not null);
        var toolPosture = await CallMcpAsync(host.Client, "protection_posture_get", new() { ["cellId"] = postureCell });
        var graphPosture = Data(await PostGraphQlAsync(host.Http,
            $$"""{ protectionPosture(cellId: "{{postureCell}}") { dataSource message posture { cellId items { total protected neverDrilled } } } }"""), "protectionPosture");
        Assert.Equal(Text(toolPosture, "dataSource"), Text(graphPosture, "dataSource"));
        Assert.Equal(Text(toolPosture.GetProperty("posture"), "cellId"), Text(graphPosture.GetProperty("posture"), "cellId"));
        Assert.Equal(toolPosture.GetProperty("posture").GetProperty("items").GetProperty("protected").GetInt32(), graphPosture.GetProperty("posture").GetProperty("items").GetProperty("protected").GetInt32());

        var sample = new DemoStageSamples().Drills(DateTimeOffset.UtcNow).First(candidate => candidate.Modules.Length > 1);
        var toolEvidence = await CallMcpAsync(host.Client, "dr_run_evidence", new() { ["operationId"] = sample.Drill.ValidationId, ["limit"] = 1 });
        var graphEvidence = Data(await PostGraphQlAsync(host.Http,
            $$"""{ drRunEvidence(operationId: "{{sample.Drill.ValidationId}}") { operationId cellId score scoreVersion overallResult dataSource message evidenceBundle rto { valueSeconds targetSeconds verdict } rpo { valueSeconds targetSeconds verdict } modules(first: 1) { totalCount nodes { stage id mode state } pageInfo { hasNextPage endCursor } } } }"""), "drRunEvidence");
        AssertEvidence(toolEvidence, graphEvidence);
        var graphModules = await WalkNestedGraphQlAsync(host.Http, "drRunEvidence", $"operationId: \"{sample.Drill.ValidationId}\"", "stage id mode state");
        var toolModules = await WalkMcpAsync(host.Client, "dr_run_evidence", new() { ["operationId"] = sample.Drill.ValidationId }, limit: 1, nestedPage: "modules");
        Assert.Equal(toolModules.Select(module => (Text(module, "stage"), Id(module))), graphModules.Select(module => (Text(module, "stage"), Id(module))));

        var toolRecoverability = await WalkMcpAsync(host.Client, "dr_recoverability_list", [], limit: 2);
        var graphRecoverability = await WalkGraphQlAsync(host.Http, "drRecoverability",
            "id kind state score scoreVersion dataSource rto { valueSeconds targetSeconds verdict } rpo { valueSeconds targetSeconds verdict }");
        Assert.Equal(toolRecoverability.Select(Id), graphRecoverability.Select(Id));
        Assert.All(toolRecoverability.Zip(graphRecoverability), pair => AssertRecoverabilityRow(pair.First, pair.Second));
    }

    [Fact]
    public async Task PlatformCapabilities_PreservesTheBootstrapScanSurfaceAndAddsExactlyEightTools()
    {
        var tools = (await host.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(tool => tool.Name, StringComparer.Ordinal);
        var capabilities = await CallMcpAsync(host.Client, "platform_capabilities");
        var domains = capabilities.GetProperty("toolDomains").EnumerateArray()
            .ToDictionary(item => Text(item, "domain"), StringComparer.Ordinal);

        Assert.Equal(BootstrapToolCount + SurfaceToolNames.Length, capabilities.GetProperty("totalTools").GetInt32());
        Assert.Equal(3, domains["stage"].GetProperty("toolCount").GetInt32());
        Assert.Equal(1, domains["protection"].GetProperty("toolCount").GetInt32());
        Assert.Equal(2, domains["scenario"].GetProperty("toolCount").GetInt32());
        Assert.Equal(ScanToolNames, tools.Keys.Where(name => name.StartsWith("scan_", StringComparison.Ordinal)).Order(StringComparer.Ordinal));
        Assert.All(ScanToolNames, name => Assert.Equal(BootstrapScanToolDescriptions[name], tools[name].Description));

        var queryFolder = Path.Combine(RepoRoot(), "tests", "fixtures", "scan-results", "queries");
        foreach (var (file, expectedHash) in BootstrapQueryHashes)
        {
            // Windows checks the fixtures out with CRLF and Linux with LF; the pinned hashes are of the LF form.
            var lfBytes = File.ReadAllBytes(Path.Combine(queryFolder, file)).Where(value => value != (byte)'\r').ToArray();
            Assert.Equal(expectedHash, Convert.ToHexString(SHA256.HashData(lfBytes)));
        }
    }

    private static void AssertScenarioReply(string scenario, string cellType, JsonElement golden, JsonElement reply, List<JsonElement> rows)
    {
        Assert.Equal(scenario, reply.GetProperty("scenario").GetProperty("id").GetString());
        Assert.Equal(cellType, reply.GetProperty("cellType").GetString());
        Assert.Equal(golden.GetProperty("applicable").GetBoolean(), reply.GetProperty("applicable").GetBoolean());
        AssertSame("scenario summary", JsonNode.Parse(golden.GetProperty("plan").GetProperty("summary").GetRawText()), JsonNode.Parse(reply.GetProperty("summary").GetRawText()));
        AssertSame("scenario suggestions", JsonNode.Parse(golden.GetProperty("suggestions").GetRawText()), JsonNode.Parse(reply.GetProperty("suggestions").GetRawText()));
        AssertSame("scenario warnings", JsonNode.Parse(golden.GetProperty("warnings").GetRawText()), JsonNode.Parse(reply.GetProperty("warnings").GetRawText()));

        var plans = golden.GetProperty("plan").GetProperty("rows").EnumerateArray().ToList();
        var diffs = golden.GetProperty("diff").EnumerateArray().ToList();
        Assert.Equal(plans.Count + diffs.Count(diff => !plans.Any(plan => Text(plan, "stage") == Text(diff, "stage") && Id(plan) == Text(diff, "module"))), rows.Count);
        foreach (var row in rows)
        {
            var plan = plans.SingleOrDefault(candidate => Text(candidate, "stage") == Text(row, "stage") && Id(candidate) == Id(row));
            if (plan.ValueKind != JsonValueKind.Undefined)
            {
                Assert.Equal(plan.GetProperty("willRun").GetBoolean(), row.GetProperty("willRun").GetBoolean());
                AssertNullableString(plan, row, "skipReason");
                Assert.Equal(Text(plan, "mode"), TextOrNull(row, "mode"));
                Assert.Equal(plan.GetProperty("required").GetBoolean(), row.GetProperty("required").GetBoolean());
                Assert.Equal(Text(plan, "maturity"), TextOrNull(row, "maturity"));
                Assert.Equal(Text(plan, "tier"), TextOrNull(row, "tier"));
                Assert.Equal(plan.GetProperty("native").GetBoolean(), row.GetProperty("native").GetBoolean());
                AssertSame("scenario prerequisites", JsonNode.Parse(plan.GetProperty("prerequisites").GetRawText()), JsonNode.Parse(row.GetProperty("prerequisites").GetRawText()));
                AssertSame("scenario estimated cost", JsonNode.Parse(plan.GetProperty("estimatedCost").GetRawText()), JsonNode.Parse(row.GetProperty("estimatedCost").GetRawText()));
            }

            var diff = diffs.SingleOrDefault(candidate => Text(candidate, "stage") == Text(row, "stage") && Text(candidate, "module") == Id(row));
            if (diff.ValueKind == JsonValueKind.Undefined)
            {
                Assert.False(row.TryGetProperty("change", out _));
                continue;
            }

            Assert.Equal(Text(diff, "change"), Text(row, "change"));
            AssertNullableString(diff, row, "reason");
            AssertSame("scenario diff before", JsonNode.Parse(diff.GetProperty("before").GetRawText()), JsonNode.Parse(row.GetProperty("before").GetRawText()));
            AssertSame("scenario diff after", JsonNode.Parse(diff.GetProperty("after").GetRawText()), JsonNode.Parse(row.GetProperty("after").GetRawText()));
        }
    }

    private static void AssertModuleSummary(JsonElement tool, JsonElement graph)
    {
        foreach (var property in new[] { "id", "displayName", "stage", "class", "maturity", "status" })
        {
            Assert.Equal(Text(tool, property), Text(graph, property));
        }
    }

    private static void AssertProfileRow(JsonElement tool, JsonElement graph)
    {
        Assert.Equal(Id(tool), Id(graph));
        Assert.Equal(Text(tool, "stage"), Text(graph, "stage"));
        Assert.Equal(tool.GetProperty("enabled").GetBoolean(), graph.GetProperty("enabled").GetBoolean());
        Assert.Equal(Text(tool, "mode"), Text(graph, "mode"));
        Assert.Equal(tool.GetProperty("required").GetBoolean(), graph.GetProperty("required").GetBoolean());
        Assert.Equal(Text(tool, "source"), Text(graph, "source"));
        AssertNullableString(tool, graph, "reason");
    }

    private static void AssertEvidence(JsonElement tool, JsonElement graph)
    {
        foreach (var property in new[] { "operationId", "cellId", "overallResult", "dataSource", "message" })
        {
            AssertNullableString(tool, graph, property);
        }
        Assert.Equal(tool.GetProperty("score").GetInt32(), graph.GetProperty("score").GetInt32());
        Assert.Equal(Text(tool, "scoreVersion"), Text(graph, "scoreVersion"));
        Assert.Equal(JsonValueKind.Null, graph.GetProperty("evidenceBundle").ValueKind);
        AssertOptionalMeasurement(tool, graph, "rto");
        AssertOptionalMeasurement(tool, graph, "rpo");
    }

    private static void AssertRecoverabilityRow(JsonElement tool, JsonElement graph)
    {
        foreach (var property in new[] { "id", "kind", "state", "dataSource" })
        {
            Assert.Equal(Text(tool, property), Text(graph, property));
        }
        Assert.Equal(tool.TryGetProperty("score", out var score) ? score.GetInt32() : (int?)null,
            graph.TryGetProperty("score", out var graphScore) && graphScore.ValueKind != JsonValueKind.Null ? graphScore.GetInt32() : null);
        Assert.Equal(TextOrNull(tool, "scoreVersion"), TextOrNull(graph, "scoreVersion"));
        AssertOptionalMeasurement(tool, graph, "rto");
        AssertOptionalMeasurement(tool, graph, "rpo");
    }

    private static void AssertOptionalMeasurement(JsonElement expectedParent, JsonElement actualParent, string property)
    {
        var expected = expectedParent.TryGetProperty(property, out var expectedValue) && expectedValue.ValueKind != JsonValueKind.Null
            ? expectedValue
            : default(JsonElement?);
        var actual = actualParent.TryGetProperty(property, out var actualValue) && actualValue.ValueKind != JsonValueKind.Null
            ? actualValue
            : default(JsonElement?);
        Assert.Equal(expected.HasValue, actual.HasValue);
        if (!expected.HasValue)
        {
            return;
        }

        Assert.Equal(IntOrNull(expected.Value, "valueSeconds"), IntOrNull(actual!.Value, "valueSeconds"));
        Assert.Equal(IntOrNull(expected.Value, "targetSeconds"), IntOrNull(actual.Value, "targetSeconds"));
        Assert.Equal(Text(expected.Value, "verdict"), Text(actual.Value, "verdict"));
    }

    private static void AssertNullableString(JsonElement expected, JsonElement actual, string property)
    {
        var expectedValue = expected.TryGetProperty(property, out var expectedProperty) && expectedProperty.ValueKind != JsonValueKind.Null
            ? expectedProperty.GetString()
            : null;
        var actualValue = actual.TryGetProperty(property, out var actualProperty) && actualProperty.ValueKind != JsonValueKind.Null
            ? actualProperty.GetString()
            : null;
        Assert.Equal(expectedValue, actualValue);
    }

    private static IReadOnlyList<Operation> DemoOperations() =>
        DemoScenarios.All(DateTimeOffset.UtcNow).Single(scenario => scenario.Id == "default").Operations;

    private static async Task<List<JsonElement>> WalkMcpAsync(
        McpClient client,
        string tool,
        Dictionary<string, object?> arguments,
        int limit,
        string? nestedPage = null)
    {
        var items = new List<JsonElement>();
        string? cursor = null;
        for (var calls = 0; calls < 2_000; calls++)
        {
            var request = new Dictionary<string, object?>(arguments) { ["limit"] = limit };
            if (cursor is not null)
            {
                request["cursor"] = cursor;
            }

            var reply = await CallMcpAsync(client, tool, request);
            var page = nestedPage is null ? reply : reply.GetProperty(nestedPage);
            items.AddRange(page.GetProperty("items").EnumerateArray().Select(item => item.Clone()));
            if (!page.GetProperty("hasMore").GetBoolean())
            {
                Assert.False(page.TryGetProperty("nextCursor", out _), $"{tool} offers a cursor on the final page");
                return items;
            }

            cursor = page.GetProperty("nextCursor").GetString();
        }

        throw new InvalidOperationException($"The cursor of {tool} never ended.");
    }

    private static async Task<List<JsonElement>> WalkGraphQlAsync(
        HttpClient client,
        string field,
        string selection,
        string? baseArguments = null)
    {
        var items = new List<JsonElement>();
        string? cursor = null;
        for (var calls = 0; calls < 2_000; calls++)
        {
            var parts = new List<string>();
            if (!string.IsNullOrWhiteSpace(baseArguments))
            {
                parts.Add(baseArguments);
            }
            parts.Add("first: 1");
            if (cursor is not null)
            {
                parts.Add($"after: {JsonSerializer.Serialize(cursor)}");
            }

            var page = Data(await PostGraphQlAsync(client,
                $$"""{ {{field}}({{string.Join(", ", parts)}}) { totalCount pageInfo { hasNextPage endCursor } nodes { {{selection}} } } }"""), field);
            items.AddRange(page.GetProperty("nodes").EnumerateArray().Select(item => item.Clone()));
            if (!page.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean())
            {
                return items;
            }
            cursor = page.GetProperty("pageInfo").GetProperty("endCursor").GetString();
        }

        throw new InvalidOperationException($"The GraphQL cursor of {field} never ended.");
    }

    private static async Task<List<JsonElement>> WalkNestedGraphQlAsync(
        HttpClient client,
        string field,
        string fieldArguments,
        string selection)
    {
        var items = new List<JsonElement>();
        string? cursor = null;
        for (var calls = 0; calls < 2_000; calls++)
        {
            var after = cursor is null ? string.Empty : $", after: {JsonSerializer.Serialize(cursor)}";
            var page = Data(await PostGraphQlAsync(client,
                $$"""{ {{field}}({{fieldArguments}}) { modules(first: 1{{after}}) { totalCount pageInfo { hasNextPage endCursor } nodes { {{selection}} } } } }"""), field)
                .GetProperty("modules");
            items.AddRange(page.GetProperty("nodes").EnumerateArray().Select(item => item.Clone()));
            if (!page.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean())
            {
                return items;
            }
            cursor = page.GetProperty("pageInfo").GetProperty("endCursor").GetString();
        }

        throw new InvalidOperationException("The GraphQL cursor of the nested modules never ended.");
    }

    private static async Task<JsonElement> CallMcpAsync(McpClient client, string tool, Dictionary<string, object?>? arguments = null)
    {
        var response = await client.CallToolAsync(tool, arguments ?? [], cancellationToken: Ct);
        Assert.True(response.IsError != true, $"{tool} failed: {ToolText(response)}");
        using var document = JsonDocument.Parse(ToolText(response));
        return document.RootElement.Clone();
    }

    private static async Task<JsonElement> PostGraphQlAsync(HttpClient client, string query)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query }), Encoding.UTF8, "application/json");
        using var response = await client.PostAsync("/graphql", content, Ct);
        var text = await response.Content.ReadAsStringAsync(Ct);
        Assert.True(response.IsSuccessStatusCode, $"POST /graphql returned {(int)response.StatusCode}: {text}");
        using var document = JsonDocument.Parse(text);
        return document.RootElement.Clone();
    }

    private static JsonElement Data(JsonElement response, string field)
    {
        Assert.False(response.TryGetProperty("errors", out var errors), errors.ToString());
        return response.GetProperty("data").GetProperty(field);
    }

    private static JsonElement ReadJson(string file)
    {
        using var document = JsonDocument.Parse(File.ReadAllBytes(file));
        return document.RootElement.Clone();
    }

    private static string RepoRoot()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null && !Directory.Exists(Path.Combine(directory.FullName, ".git")) && !File.Exists(Path.Combine(directory.FullName, ".git")))
        {
            directory = directory.Parent;
        }

        return directory?.FullName ?? throw new InvalidOperationException("Repository root not found.");
    }

    private static string Id(JsonElement item) => item.GetProperty("id").GetString()!;

    private static string Text(JsonElement item, string property) => item.GetProperty(property).GetString()!;

    private static string? TextOrNull(JsonElement item, string property) =>
        item.TryGetProperty(property, out var value) && value.ValueKind != JsonValueKind.Null ? value.GetString() : null;

    private static int? IntOrNull(JsonElement item, string property) =>
        item.TryGetProperty(property, out var value) && value.ValueKind != JsonValueKind.Null ? value.GetInt32() : null;

    private static string ToolText(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));

    private static JsonNode? ToNode<T>(T value) => JsonSerializer.SerializeToNode(value, McpJsonUtilities.DefaultOptions);

    private static JsonNode? WithoutSampleClock(JsonNode? node)
    {
        var copy = node?.DeepClone();
        if (copy?["posture"] is JsonObject posture)
        {
            posture.Remove("checkedAt");
            if (posture["items"] is JsonObject items)
            {
                items.Remove("lastDrillAt");
            }
        }
        return copy;
    }

    private static JsonNode? WithoutNulls(JsonNode? node) => node switch
    {
        JsonObject members => new JsonObject(members.Where(member => member.Value is not null)
            .Select(member => KeyValuePair.Create(member.Key, WithoutNulls(member.Value)))),
        JsonArray items => new JsonArray([.. items.Select(WithoutNulls)]),
        _ => node?.DeepClone(),
    };

    private static void AssertSame(string where, JsonNode? expected, JsonNode? actual) =>
        Assert.True(JsonNode.DeepEquals(WithoutNulls(expected), WithoutNulls(actual)),
            $"{where} differs.{Environment.NewLine}expected: {WithoutNulls(expected)?.ToJsonString()}{Environment.NewLine}actual: {WithoutNulls(actual)?.ToJsonString()}");
}

public sealed class StageSurfaceWorkspaceEndToEndTests
{
    private const string WorkspaceId = "00000000-0000-0000-0000-000000000027";
    private const string OperationId = "val-stage-e2e-001";
    private const string CellId = "cell-stage-e2e-001";

    private static CancellationToken Ct => Xunit.TestContext.Current.CancellationToken;

    [Fact]
    public async Task WorkspaceHost_UsesRecordedValuesAndCountsOnlyDataAcrossToolsFieldsPagesAndLogs()
    {
        var canary = "CANARY-" + Guid.NewGuid().ToString("N");
        var row = CreateWorkspaceRow(canary, includePostureMeasurements: true);
        var runner = new FakeStageQueryRunner(StageRowFixtures.Table(row));
        var logs = new CapturedLogs();
        await using var factory = CreateWorkspaceHost(runner, logs);
        var token = TestIdentityProvider.CreateToken(ForgeRoles.PlatformAdmin);
        await using var mcp = await McpTestClient.ConnectAsync(factory, token);
        using var http = AuthorizedClient(factory, token);

        var output = new List<string>();
        var modulePage = await CallMcpAsync(mcp, "stage_module_list", new() { ["limit"] = 1 });
        output.Add(modulePage.GetRawText());
        var module = await CallMcpAsync(mcp, "stage_module_get", new() { ["stageModuleId"] = "resiliency-posture" });
        var expectedResiliencyMaturity = (await factory.Services.GetRequiredService<IStageModuleCatalogService>()
            .GetAsync("resiliency-posture", Ct)).Maturity;
        output.Add(module.GetRawText());
        Assert.Equal("Resiliency in Azure posture (preview)", Text(module, "displayName"));
        Assert.Equal(expectedResiliencyMaturity, Text(module, "maturity"));
        Assert.Contains(module.GetProperty("prerequisites").EnumerateArray(), prerequisite => Text(prerequisite, "id") == "shape-unconfirmed");

        var profile = await CallMcpAsync(mcp, "stage_profile_resolve", new()
        {
            ["cellType"] = ScanCellTypes.ValidationTwin,
            ["stage"] = ScoreStages.Protect,
            ["limit"] = 1,
        });
        output.Add(profile.GetRawText());
        Assert.True(profile.GetProperty("total").GetInt32() > 0);

        var scenarios = await CallMcpAsync(mcp, "scenario_list", new() { ["limit"] = 1 });
        output.Add(scenarios.GetRawText());
        var scenarioId = Text(Assert.Single(scenarios.GetProperty("items").EnumerateArray()), "id");
        var resolution = await CallMcpAsync(mcp, "scenario_resolve", new()
        {
            ["scenarioId"] = scenarioId,
            ["cellType"] = ScanCellTypes.ValidationTwin,
            ["limit"] = 1,
        });
        output.Add(resolution.GetRawText());
        Assert.True(resolution.GetProperty("rows").GetProperty("total").GetInt32() > 0);

        var posture = await CallMcpAsync(mcp, "protection_posture_get", new() { ["cellId"] = CellId });
        output.Add(posture.GetRawText());
        Assert.Equal(ScanResultsSources.Workspace, Text(posture, "dataSource"));
        Assert.Equal(14, posture.GetProperty("posture").GetProperty("items").GetProperty("protected").GetInt32());
        Assert.Equal(3, posture.GetProperty("posture").GetProperty("items").GetProperty("neverDrilled").GetInt32());
        Assert.Empty(posture.GetProperty("posture").GetProperty("vaults").EnumerateArray());
        Assert.Empty(posture.GetProperty("posture").GetProperty("findings").EnumerateArray());
        Assert.False(posture.GetProperty("posture").TryGetProperty("scope", out _));

        var evidence = await CallMcpAsync(mcp, "dr_run_evidence", new()
        {
            ["operationId"] = OperationId,
            ["limit"] = 2,
        });
        output.Add(evidence.GetRawText());
        Assert.Equal(91, evidence.GetProperty("score").GetInt32());
        Assert.Equal(1260, evidence.GetProperty("rto").GetProperty("valueSeconds").GetInt32());
        Assert.Equal(3600, evidence.GetProperty("rto").GetProperty("targetSeconds").GetInt32());
        Assert.Equal(ScoreVerdicts.Met, Text(evidence.GetProperty("rto"), "verdict"));
        Assert.False(evidence.GetProperty("rpo").TryGetProperty("valueSeconds", out _));
        Assert.Equal(ScoreVerdicts.Unknown, Text(evidence.GetProperty("rpo"), "verdict"));
        Assert.Equal(StageResultsMessages.EvidencePointer, Text(evidence, "message"));
        Assert.Equal(ScanResultsSources.Workspace, Text(evidence, "dataSource"));
        Assert.Contains(evidence.GetProperty("modules").GetProperty("items").EnumerateArray(), moduleRow => Id(moduleRow) == "resiliency-posture");

        var recoverability = await CallMcpAsync(mcp, "dr_recoverability_list", new() { ["limit"] = 1 });
        output.Add(recoverability.GetRawText());
        var recoverabilityRow = Assert.Single(recoverability.GetProperty("items").EnumerateArray());
        Assert.Equal(RecoverabilityKinds.Cell, Text(recoverabilityRow, "kind"));
        Assert.Equal(ScanResultsSources.Workspace, Text(recoverabilityRow, "dataSource"));
        Assert.Equal(91, recoverabilityRow.GetProperty("score").GetInt32());
        Assert.Equal(3, recoverabilityRow.GetProperty("neverProven").GetInt32());
        Assert.Equal(1260, recoverabilityRow.GetProperty("rto").GetProperty("valueSeconds").GetInt32());
        Assert.Equal(ScoreVerdicts.Unknown, Text(recoverabilityRow.GetProperty("rpo"), "verdict"));
        Assert.DoesNotContain(recoverability.GetProperty("items").EnumerateArray(), rowItem => Text(rowItem, "kind") == RecoverabilityKinds.Workload);

        var graphQl = await PostGraphQlAsync(http,
            $$"""
            {
              stageModules(first: 1) { nodes { id } }
              stageModule(id: "resiliency-posture") { id displayName maturity prerequisites { id } }
              stageProfile(cellType: "{{ScanCellTypes.ValidationTwin}}", stage: "{{ScoreStages.Protect}}", first: 1) { nodes { id } }
              scenarios(first: 1) { nodes { id } }
              protectionPosture(cellId: "{{CellId}}") { dataSource posture { items { protected neverDrilled } } }
              drRunEvidence(operationId: "{{OperationId}}") { operationId score dataSource rpo { valueSeconds verdict } modules(first: 1) { nodes { id state } } }
              drRecoverability(first: 1) { nodes { id kind score dataSource rto { valueSeconds targetSeconds verdict } rpo { valueSeconds verdict } } }
            }
            """);
        output.Add(graphQl.GetRawText());
        Assert.False(graphQl.TryGetProperty("errors", out _), graphQl.ToString());
        var graphData = graphQl.GetProperty("data");
        Assert.Equal(expectedResiliencyMaturity, Text(graphData.GetProperty("stageModule"), "maturity"));
        Assert.Equal(91, graphData.GetProperty("drRunEvidence").GetProperty("score").GetInt32());
        Assert.Equal(ScoreVerdicts.Unknown, Text(graphData.GetProperty("drRunEvidence").GetProperty("rpo"), "verdict"));
        Assert.Equal(RecoverabilityKinds.Cell, Text(graphData.GetProperty("drRecoverability").GetProperty("nodes")[0], "kind"));

        using var pages = new StageRealPagesContext();
        pages.UseHostServices(factory.Services);
        pages.Render<FluentTooltipProvider>();
        var bladeHost = pages.Render<BladeHost>();
        var page = pages.Render<Recoverability>();
        page.WaitForAssertion(() =>
        {
            Assert.Contains("Workspace results", page.Markup, StringComparison.Ordinal);
            Assert.Contains("91", page.Markup, StringComparison.Ordinal);
            Assert.Contains("21 min / 1 hr target", page.Markup, StringComparison.Ordinal);
            Assert.Contains("Not measured / 15 min target", page.Markup, StringComparison.Ordinal);
        }, TimeSpan.FromSeconds(10));
        output.Add(page.Markup);
        Assert.Equal("3", page.Find("[data-testid='posture-count']").TextContent.Trim());
        Assert.Contains("1 CELL", page.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("sample data", page.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("Orders database", page.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("9999", VisibleText(page), StringComparison.Ordinal);
        Assert.DoesNotContain("8888", VisibleText(page), StringComparison.Ordinal);
        var unknownBadge = Assert.Single(page.FindAll("fluent-badge"), badge => badge.TextContent.Trim() == "Not measured");
        Assert.Contains(StatusColors.Neutral, unknownBadge.OuterHtml, StringComparison.Ordinal);
        Assert.DoesNotContain(StatusColors.Success, unknownBadge.OuterHtml, StringComparison.Ordinal);

        Button(page, "View details").Click();
        bladeHost.WaitForAssertion(() =>
        {
            Assert.Contains("Resiliency in Azure posture (preview)", bladeHost.Markup, StringComparison.Ordinal);
            Assert.Contains(expectedResiliencyMaturity, bladeHost.Markup, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("unavailable", bladeHost.Markup, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("shape-unconfirmed", bladeHost.Markup, StringComparison.Ordinal);
            Assert.Contains("The recorded result carries no reason", bladeHost.Markup, StringComparison.Ordinal);
        }, TimeSpan.FromSeconds(10));
        output.Add(bladeHost.Markup);
        Assert.Empty(page.FindAll("iframe, embed, object"));
        Assert.Empty(bladeHost.FindAll("iframe, embed, object"));

        var allOutput = string.Join('\n', output);
        Assert.DoesNotContain(canary, allOutput, StringComparison.Ordinal);
        Assert.All(logs.Entries, entry => Assert.DoesNotContain(canary, entry.Message, StringComparison.Ordinal));
        var stagePlans = runner.Plans.Where(plan => plan.Kql.Contains("StageModuleResults", StringComparison.Ordinal)).ToList();
        Assert.NotEmpty(stagePlans);
        Assert.Contains(stagePlans, plan => plan.Kql.Contains("where CellId ==", StringComparison.Ordinal));
        Assert.Contains(stagePlans, plan => plan.Kql.Contains("where ValidationId ==", StringComparison.Ordinal));
        Assert.Contains(stagePlans, plan => !plan.Kql.Contains(" where ", StringComparison.Ordinal));
        Assert.All(stagePlans, plan =>
        {
            Assert.Contains("StageModuleResults", plan.Kql, StringComparison.Ordinal);
            Assert.Contains("MeasuredRto", plan.Kql, StringComparison.Ordinal);
            Assert.Contains("MeasuredRpo", plan.Kql, StringComparison.Ordinal);
            Assert.Contains("ScoreVersion", plan.Kql, StringComparison.Ordinal);
        });
    }

    [Fact]
    public async Task WorkspaceHost_WithoutEitherPostureMeasurementShowsTheMissingStateAndNoCountOrWorkload()
    {
        var runner = new FakeStageQueryRunner(StageRowFixtures.Table(CreateWorkspaceRow("CANARY-POSTURE-" + Guid.NewGuid().ToString("N"), includePostureMeasurements: false)));
        await using var factory = CreateWorkspaceHost(runner, new CapturedLogs());
        var token = TestIdentityProvider.CreateToken(ForgeRoles.Operator);
        await using var mcp = await McpTestClient.ConnectAsync(factory, token);

        var posture = await CallMcpAsync(mcp, "protection_posture_get", new() { ["cellId"] = CellId });
        Assert.Equal(ScanResultsSources.Workspace, Text(posture, "dataSource"));
        Assert.Equal(StageResultsMessages.NoPostureMeasurement, Text(posture, "message"));
        Assert.False(posture.TryGetProperty("posture", out _));

        var recoverability = await CallMcpAsync(mcp, "dr_recoverability_list", new() { ["limit"] = 10 });
        var row = Assert.Single(recoverability.GetProperty("items").EnumerateArray());
        Assert.False(row.TryGetProperty("neverProven", out _));

        using var pages = new StageRealPagesContext();
        pages.UseHostServices(factory.Services);
        var page = pages.Render<Recoverability>();
        page.WaitForAssertion(() =>
        {
            Assert.Empty(page.FindAll("[data-testid='posture-count']"));
            Assert.Contains(StageResultsMessages.NoPostureMeasurement, page.Markup, StringComparison.Ordinal);
        }, TimeSpan.FromSeconds(10));
        Assert.DoesNotContain("(sample)", page.Markup, StringComparison.Ordinal);
        Assert.All(page.FindAll("tbody tr.fluent-data-grid-row"), row =>
            Assert.Contains(RecoverabilityKinds.Cell, row.TextContent, StringComparison.Ordinal));
    }

    [Fact]
    public async Task WorkspaceFailure_ReturnsUnavailableThroughToolsFieldsAndPageWithoutLeakingTheFailureText()
    {
        var canary = "CANARY-" + Guid.NewGuid().ToString("N");
        var failure = new DependencyUnavailableException(
            "Recorded drill results can't be read from the workspace (service-error).",
            new InvalidOperationException($"private workspace detail {canary}"));
        var runner = new FakeStageQueryRunner(StageRowFixtures.Table(CreateWorkspaceRow(canary))) { Failure = failure };
        var logs = new ExceptionCapturingLogs();
        await using var factory = CreateWorkspaceHost(runner, logs);
        var token = TestIdentityProvider.CreateToken(ForgeRoles.PlatformAdmin);
        await using var mcp = await McpTestClient.ConnectAsync(factory, token);
        using var http = AuthorizedClient(factory, token);

        var toolCalls = new[]
        {
            (Tool: "protection_posture_get", Arguments: new Dictionary<string, object?> { ["cellId"] = CellId }),
            (Tool: "dr_recoverability_list", Arguments: new Dictionary<string, object?>()),
            (Tool: "dr_run_evidence", Arguments: new Dictionary<string, object?> { ["operationId"] = OperationId }),
        };
        var output = new List<string>();
        foreach (var (tool, arguments) in toolCalls)
        {
            var response = await CallMcpFailureAsync(mcp, tool, arguments);
            output.Add(response);
            Assert.Equal("UNAVAILABLE: Recorded drill results can't be read from the workspace (service-error).", response);
        }

        foreach (var query in new[]
        {
            $$"""{ protectionPosture(cellId: "{{CellId}}") { dataSource } }""",
            "{ drRecoverability(first: 1) { nodes { id } } }",
            $$"""{ drRunEvidence(operationId: "{{OperationId}}") { operationId } }""",
        })
        {
            var graph = await PostGraphQlAsync(http, query);
            output.Add(graph.GetRawText());
            var error = Assert.Single(graph.GetProperty("errors").EnumerateArray());
            Assert.Equal("UNAVAILABLE", Text(error.GetProperty("extensions"), "code"));
            Assert.Equal("Recorded drill results can't be read from the workspace (service-error).", Text(error, "message"));
        }

        using var pages = new StageRealPagesContext();
        pages.UseHostServices(factory.Services);
        var page = pages.Render<Recoverability>();
        page.WaitForAssertion(() => Assert.Contains("Error loading recoverability", page.Markup, StringComparison.Ordinal), TimeSpan.FromSeconds(10));
        output.Add(page.Markup);
        Assert.DoesNotContain("sample data", page.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("Demo data", page.Markup, StringComparison.Ordinal);

        var allOutput = string.Join('\n', output);
        Assert.DoesNotContain(canary, allOutput, StringComparison.Ordinal);
        Assert.All(logs.Entries, entry =>
        {
            Assert.DoesNotContain(canary, entry.Message, StringComparison.Ordinal);
            Assert.DoesNotContain(canary, entry.Exception?.ToString() ?? string.Empty, StringComparison.Ordinal);
        });
    }

    [Fact]
    public async Task UnconfiguredHost_UsesEmptySourceHonestAnswersAndNeverShowsSampleOrDemoNumbers()
    {
        await using var factory = CreateUnconfiguredHost();
        var token = TestIdentityProvider.CreateToken(ForgeRoles.PlatformAdmin);
        await using var mcp = await McpTestClient.ConnectAsync(factory, token);
        using var http = AuthorizedClient(factory, token);
        var drillService = Assert.IsType<DrValidationService>(factory.Services.GetRequiredService<IDrValidationService>());
        drillService.SeedOperation(new Operation
        {
            Id = "op-unconfigured",
            CellId = "cell-unconfigured",
            CustomerId = "cust-unconfigured",
            OperationType = "dr-validation",
            Status = OperationStatus.Succeeded,
            StartedAt = DateTimeOffset.UtcNow.AddMinutes(-30),
            CompletedAt = DateTimeOffset.UtcNow,
        });

        var posture = await CallMcpAsync(mcp, "protection_posture_get", new() { ["cellId"] = "cell-unconfigured" });
        Assert.Equal(ScanResultsSources.Unconfigured, Text(posture, "dataSource"));
        Assert.Equal(StageResultsMessages.Unconfigured, Text(posture, "message"));
        Assert.False(posture.TryGetProperty("posture", out _));

        var recoverability = await CallMcpAsync(mcp, "dr_recoverability_list");
        Assert.Empty(recoverability.GetProperty("items").EnumerateArray());
        Assert.Equal(StageResultsMessages.Unconfigured, Text(recoverability, "message"));

        var evidence = await CallMcpAsync(mcp, "dr_run_evidence", new() { ["operationId"] = "op-unconfigured" });
        Assert.Equal(ScanResultsSources.Unconfigured, Text(evidence, "dataSource"));
        Assert.Empty(evidence.GetProperty("modules").GetProperty("items").EnumerateArray());
        Assert.Equal(StageResultsMessages.Unconfigured, Text(evidence.GetProperty("modules"), "message"));

        var graphQl = await PostGraphQlAsync(http,
            """
            {
              protectionPosture(cellId: "cell-unconfigured") { dataSource message posture { cellId } }
              drRecoverability(first: 1) { nodes { id } }
              drRunEvidence(operationId: "op-unconfigured") { dataSource modulesMessage modules { nodes { id } } }
            }
            """);
        Assert.False(graphQl.TryGetProperty("errors", out _), graphQl.ToString());
        Assert.Equal(ScanResultsSources.Unconfigured, Text(graphQl.GetProperty("data").GetProperty("protectionPosture"), "dataSource"));
        Assert.Equal(ScanResultsSources.Unconfigured, Text(graphQl.GetProperty("data").GetProperty("drRunEvidence"), "dataSource"));

        using var pages = new StageRealPagesContext();
        pages.UseHostServices(factory.Services);
        var page = pages.Render<Recoverability>();
        page.WaitForAssertion(() =>
        {
            Assert.Contains("Not configured", page.Markup, StringComparison.Ordinal);
            Assert.Contains(StageResultsMessages.Unconfigured, page.Markup, StringComparison.Ordinal);
            Assert.Empty(page.FindAll("[data-testid='posture-count']"));
        }, TimeSpan.FromSeconds(10));
        Assert.DoesNotContain("sample data", page.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("Demo data", page.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("92", VisibleText(page), StringComparison.Ordinal);
        Assert.Empty(page.FindComponents<RecoverabilityGrid>());
    }

    private static JsonObject CreateWorkspaceRow(string canary, bool includePostureMeasurements = true)
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("both.json"));
        var measured = StageRowFixtures.Row("measured-met.json");
        row["TimeGenerated"] = "2026-11-30T12:00:00Z";
        row["CellId"] = CellId;
        row["CustomerId"] = "cust-stage-e2e";
        row["ValidationId"] = OperationId;
        row["OverallResult"] = "pass";
        row["ConfidenceScore"] = 91;
        row["SmokeTestResults"] = JsonNode.Parse($$"""[{"result":"pass","testName":"{{canary}}","errorMessage":"{{canary}}"}]""");
        row["ValidationSchedule"] = canary;
        row["ManifestVersion"] = canary;
        row["PipelineRunId"] = canary;
        row["MeasuredRto"] = measured["MeasuredRto"]!.DeepClone();
        row["MeasuredRpo"] = JsonNode.Parse("""
            {
              "basis":"rpo","valueSeconds":null,"targetSeconds":900,
              "verdict":"unknown","reason":"not-measured","source":"none","confidence":"none","bound":"none","byWorkload":[]
            }
            """);
        row["ScoreVersion"] = "2.0";
        row["UnknownFreeText"] = canary;

        var resiliency = (JsonObject)StageRowFixtures.Entry(row, ScoreStages.Score, "rto-collector").DeepClone();
        resiliency["stage"] = ScoreStages.Protect;
        resiliency["id"] = "resiliency-posture";
        resiliency["coverage"]!["state"] = ScanCoverageStates.Unavailable;
        resiliency["coverage"]!["fraction"] = 0;
        resiliency["coverage"]!.AsObject().Remove("reason");
        row["StageModuleResults"]!.AsArray().Add(resiliency);

        if (!includePostureMeasurements)
        {
            StageRowFixtures.Inventory(row)["measurements"] = new JsonArray();
        }

        AddCanaryExtra(row, canary);
        return row;
    }

    private static void AddCanaryExtra(JsonNode node, string canary)
    {
        switch (node)
        {
            case JsonObject members:
                foreach (var pair in members.ToList())
                {
                    if (pair.Value is JsonValue value && value.TryGetValue<string>(out _) && IsFreeTextMember(pair.Key))
                    {
                        members[pair.Key] = canary;
                    }
                    else if (pair.Value is JsonNode child)
                    {
                        AddCanaryExtra(child, canary);
                    }
                }
                members["extra"] = canary;
                break;
            case JsonArray items:
                foreach (var value in items.OfType<JsonNode>())
                {
                    AddCanaryExtra(value, canary);
                }
                break;
        }
    }

    private static bool IsFreeTextMember(string name) =>
        name.Equals("reason", StringComparison.OrdinalIgnoreCase)
        || name.Equals("message", StringComparison.OrdinalIgnoreCase)
        || name.Equals("title", StringComparison.OrdinalIgnoreCase)
        || name.Equals("description", StringComparison.OrdinalIgnoreCase)
        || name.Equals("detail", StringComparison.OrdinalIgnoreCase)
        || name.Equals("remediation", StringComparison.OrdinalIgnoreCase)
        || name.Equals("errorMessage", StringComparison.OrdinalIgnoreCase)
        || name.Equals("testName", StringComparison.OrdinalIgnoreCase)
        || name.Equals("ValidationSchedule", StringComparison.OrdinalIgnoreCase)
        || name.Equals("ManifestVersion", StringComparison.OrdinalIgnoreCase)
        || name.Equals("PipelineRunId", StringComparison.OrdinalIgnoreCase)
        || name.Equals("UnknownFreeText", StringComparison.OrdinalIgnoreCase);

    private static WebApplicationFactory<Program> CreateWorkspaceHost(FakeStageQueryRunner runner, ILoggerProvider logs) =>
        TestHosts.RealDeployment().WithWebHostBuilder(builder =>
        {
            builder.UseSetting("ScanResults:Source", ScanResultsSources.Workspace);
            builder.UseSetting("ScanResults:WorkspaceId", WorkspaceId);
            builder.UseSetting("ScanResults:CacheSeconds", "0");
            builder.ConfigureLogging(logging => logging.AddProvider(logs));
            builder.ConfigureTestServices(services =>
            {
                services.RemoveAll<IScanResultsQueryRunner>();
                services.AddSingleton<IScanResultsQueryRunner>(runner);
            });
        });

    private static WebApplicationFactory<Program> CreateUnconfiguredHost() =>
        TestHosts.RealDeployment().WithWebHostBuilder(builder => builder.ConfigureTestServices(services =>
        {
            services.RemoveAll<IDrValidationService>();
            services.AddSingleton<IDrValidationService>(serviceProvider =>
                ActivatorUtilities.CreateInstance<DrValidationService>(serviceProvider, false));
        }));

    private static HttpClient AuthorizedClient(WebApplicationFactory<Program> factory, string token)
    {
        var http = factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return http;
    }

    private static async Task<JsonElement> CallMcpAsync(McpClient client, string tool, Dictionary<string, object?>? arguments = null)
    {
        var response = await client.CallToolAsync(tool, arguments ?? [], cancellationToken: Ct);
        Assert.True(response.IsError != true, $"{tool} failed: {ToolText(response)}");
        using var document = JsonDocument.Parse(ToolText(response));
        return document.RootElement.Clone();
    }

    private static async Task<string> CallMcpFailureAsync(McpClient client, string tool, Dictionary<string, object?> arguments)
    {
        var response = await client.CallToolAsync(tool, arguments, cancellationToken: Ct);
        Assert.True(response.IsError, $"{tool} unexpectedly succeeded");
        return ToolText(response);
    }

    private static async Task<JsonElement> PostGraphQlAsync(HttpClient client, string query)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query }), Encoding.UTF8, "application/json");
        using var response = await client.PostAsync("/graphql", content, Ct);
        var text = await response.Content.ReadAsStringAsync(Ct);
        Assert.True(response.IsSuccessStatusCode, $"POST /graphql returned {(int)response.StatusCode}: {text}");
        using var document = JsonDocument.Parse(text);
        return document.RootElement.Clone();
    }

    private static string Id(JsonElement item) => item.GetProperty("id").GetString()!;

    private static string Text(JsonElement item, string property) => item.GetProperty(property).GetString()!;

    private static string ToolText(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));

    // The markup carries random element ids, so a number is only checked against the text that a reader sees.
    private static string VisibleText(IRenderedComponent<Recoverability> page) =>
        string.Concat(page.Nodes.Select(node => node.TextContent));

    private static AngleSharp.Dom.IElement Button(IRenderedComponent<Recoverability> page, string text) =>
        page.FindAll("fluent-button").Single(button => string.Join(' ', button.TextContent.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)) == text);
}

public sealed class StageSurfaceDemoPageEndToEndTests : BladeTestBase, IClassFixture<StageSurfaceHost>
{
    private readonly StageSurfaceHost _host;

    public StageSurfaceDemoPageEndToEndTests(StageSurfaceHost host)
    {
        _host = host;
        UseHostServices(host.Services);
    }

    [Fact]
    public async Task DesignerAndRecoverability_RenderFromTheRealDemoServicesAndOpenTheirReadOnlyBlades()
    {
        Render<FluentTooltipProvider>();
        var bladeHost = Render<BladeHost>();
        var designer = Render<ManifestDesigner>();
        designer.WaitForAssertion(() =>
        {
            Assert.Contains("Scenario templates", designer.Markup, StringComparison.Ordinal);
            Assert.Contains("Preview scenario", designer.Markup, StringComparison.Ordinal);
        }, DispatcherWait);

        Button(designer, "Preview scenario").Click();
        bladeHost.WaitForAssertion(() =>
        {
            Assert.Contains("Scenario plan summary", bladeHost.Markup, StringComparison.Ordinal);
            Assert.Contains("Resolved plan", bladeHost.Markup, StringComparison.Ordinal);
            Assert.DoesNotContain("Apply", bladeHost.Markup, StringComparison.Ordinal);
            Assert.DoesNotContain("Save", bladeHost.Markup, StringComparison.Ordinal);
        }, DispatcherWait);

        await Blades.PopAsync();
        var recoverability = Render<Recoverability>();
        recoverability.WaitForAssertion(() =>
        {
            Assert.Contains("Demo data", recoverability.Markup, StringComparison.Ordinal);
            Assert.Contains("sample data", recoverability.Markup, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("Orders database (sample)", recoverability.Markup, StringComparison.Ordinal);
            Assert.Contains(RecoverabilityKinds.Workload, recoverability.Markup, StringComparison.Ordinal);
            Assert.Matches("^[0-9]+$", recoverability.Find("[data-testid='posture-count']").TextContent.Trim());
        }, DispatcherWait);

        recoverability.FindAll("fluent-button")
            .First(button => string.Join(' ', button.TextContent.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)) == "View details")
            .Click();
        bladeHost.WaitForAssertion(() =>
        {
            Assert.Contains("Recoverability details", bladeHost.Markup, StringComparison.Ordinal);
            Assert.Contains("Last drill modules", bladeHost.Markup, StringComparison.Ordinal);
        }, DispatcherWait);
    }

    [Fact]
    public void Rollups_DefaultToNoLinks_AndConfiguredHttpsLinksAreOptionalExternalOnlyWithoutEmbedding()
    {
        Render<FluentTooltipProvider>();
        var unconfigured = Render<Recoverability>();
        unconfigured.WaitForAssertion(() => Assert.DoesNotContain("Loading recoverability", unconfigured.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("optional Grafana", unconfigured.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("optional Power BI", unconfigured.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.Empty(unconfigured.FindAll("fluent-anchor-button, iframe, embed, object"));

        using var configuredPages = new StageRealPagesContext();
        configuredPages.UseHostServices(_host.Services, new RollupLinkOptions
        {
            GrafanaUrl = "https://grafana.example.test/d/forge",
            PowerBiUrl = "https://app.powerbi.example.test/report",
        });
        configuredPages.Render<FluentTooltipProvider>();
        var configuredBladeHost = configuredPages.Render<BladeHost>();
        var configured = configuredPages.Render<Recoverability>();
        configured.WaitForAssertion(() => Assert.Equal(2, configured.FindAll("fluent-anchor-button").Count), DispatcherWait);
        Assert.All(configured.FindAll("fluent-anchor-button"), link =>
        {
            Assert.Equal("_blank", link.GetAttribute("target"));
            Assert.Equal("noopener noreferrer", link.GetAttribute("rel"));
        });
        Assert.Contains("optional Grafana", configured.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("optional Power BI", configured.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.Empty(configured.FindAll("iframe, embed, object"));

        configured.FindAll("fluent-button")
            .First(button => string.Join(' ', button.TextContent.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)) == "View details")
            .Click();
        configuredBladeHost.WaitForAssertion(
            () => Assert.Contains("Recoverability details", configuredBladeHost.Markup, StringComparison.Ordinal),
            DispatcherWait);
        Assert.Empty(configuredBladeHost.FindAll("iframe, embed, object, script[src*='powerbi']"));
    }

    private void UseHostServices(IServiceProvider hostServices)
    {
        Services.RemoveAll<IScenarioService>();
        Services.AddSingleton(hostServices.GetRequiredService<IScenarioService>());
        Services.RemoveAll<ScenarioResolver>();
        Services.AddSingleton(hostServices.GetRequiredService<ScenarioResolver>());
        Services.RemoveAll<IStageResultsService>();
        Services.AddSingleton(hostServices.GetRequiredService<IStageResultsService>());
        Services.RemoveAll<IStageModuleCatalogService>();
        Services.AddSingleton(hostServices.GetRequiredService<IStageModuleCatalogService>());
        Services.RemoveAll<IScanResultsReader>();
        Services.AddSingleton(hostServices.GetRequiredService<IScanResultsReader>());
        Services.RemoveAll<IOptions<RollupLinkOptions>>();
        Services.AddSingleton(Options.Create(new RollupLinkOptions()));
    }
}

internal sealed class ExceptionCapturingLogs : ILoggerProvider
{
    private readonly ConcurrentQueue<CapturedExceptionLog> _entries = new();

    public IReadOnlyCollection<CapturedExceptionLog> Entries => _entries;

    public ILogger CreateLogger(string categoryName) => new Logger(categoryName, _entries);

    public void Dispose()
    {
    }

    private sealed class Logger(string category, ConcurrentQueue<CapturedExceptionLog> entries) : ILogger
    {
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => true;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter) =>
            entries.Enqueue(new CapturedExceptionLog(category, logLevel, formatter(state, exception), exception));
    }
}

internal sealed record CapturedExceptionLog(string Category, LogLevel Level, string Message, Exception? Exception);

internal sealed class FakeStageQueryRunner(LogsTable table) : IScanResultsQueryRunner
{
    public DependencyUnavailableException? Failure { get; init; }

    public List<ScanResultsQueryPlan> Plans { get; } = [];

    public Task<LogsTable> RunAsync(ScanResultsQueryPlan plan, CancellationToken ct = default)
    {
        Plans.Add(plan);
        return Failure is null
            ? Task.FromResult(table)
            : Task.FromException<LogsTable>(Failure);
    }
}

internal sealed class StageRealPagesContext : BladeTestBase
{
    public void UseHostServices(IServiceProvider hostServices, RollupLinkOptions? rollups = null)
    {
        Replace<IStageResultsService>(hostServices);
        Replace<IStageModuleCatalogService>(hostServices);
        Replace<IScenarioService>(hostServices);
        Replace<ScenarioResolver>(hostServices);
        Replace<IScanResultsReader>(hostServices);
        Services.RemoveAll<IOptions<RollupLinkOptions>>();
        Services.AddSingleton(Options.Create(rollups ?? new RollupLinkOptions()));
    }

    private void Replace<T>(IServiceProvider hostServices)
        where T : class
    {
        Services.RemoveAll<T>();
        Services.AddSingleton(hostServices.GetRequiredService<T>());
    }
}
