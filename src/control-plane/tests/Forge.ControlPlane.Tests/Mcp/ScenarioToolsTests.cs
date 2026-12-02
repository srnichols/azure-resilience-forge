using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Mcp.Tools;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using ModelContextProtocol;
using ModelContextProtocol.Protocol;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// The scenario tools: <c>scenario_list</c> and <c>scenario_resolve</c>, through the real MCP
/// endpoint of one demo host. Each reads and nothing more: the templates ship with the app, a manifest is read from the control plane's own store and never
/// written, and nothing is sent to Azure. <c>scenario_resolve</c> answers one object, a summary with the cost meters, the suggestions and the warnings cut at
/// their caps, and its rows as a page ordered by stage and then id. A strict mock proves that a bad <c>limit</c> or <c>cursor</c> is refused before any service
/// is read. Every expectation about the data is read from the services at run time.
/// </summary>
public sealed partial class ScenarioToolsTests(McpErrorContractTests.DemoHost demo) : IClassFixture<McpErrorContractTests.DemoHost>
{
    private const string ListTool = "scenario_list";
    private const string ResolveTool = "scenario_resolve";

    private const string AnotherSearch = "VALIDATION: cursor belongs to a different search. Leave cursor out to start again with these filters.";

    private const string Recovery = "recovery:\n  mode: basic\n  regions: [primary]\n";

    private static readonly string[] ToolNames = [ListTool, ResolveTool];

    private static readonly string[] UnorderedIds = ["zeta", "alpha", "mid"];

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private IScenarioService Scenarios => demo.Services.GetRequiredService<IScenarioService>();

    // ---- what the server lists

    [Fact]
    public async Task TheTwoTools_AreListed_EachReadOnly_AndTheScenarioDomainIsCounted()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(tool => tool.Name, StringComparer.Ordinal);

        Assert.All(ToolNames, name => Assert.True(tools.ContainsKey(name), $"{name} is not listed"));
        Assert.All(ToolNames, name => Assert.True(tools[name].ProtocolTool.Annotations?.ReadOnlyHint, $"{name} must be marked read-only"));
        Assert.Equal([ListTool, ResolveTool], tools.Keys.Where(name => name.StartsWith("scenario_", StringComparison.Ordinal)).Order(StringComparer.Ordinal));
        foreach (var name in ToolNames)
        {
            var descriptions = new List<string> { tools[name].Description };
            descriptions.AddRange(tools[name].ProtocolTool.InputSchema.GetProperty("properties").EnumerateObject()
                .Select(parameter => parameter.Value.TryGetProperty("description", out var description) ? description.GetString()! : string.Empty));
            Assert.All(descriptions, description => Assert.DoesNotMatch(PlanningId(), description));
            Assert.All(descriptions.Skip(1), description => Assert.NotEmpty(description));
        }

        var capabilities = await CallAsync("platform_capabilities", []);
        var domains = capabilities.GetProperty("toolDomains").EnumerateArray().ToDictionary(domain => domain.GetProperty("domain").GetString()!, StringComparer.Ordinal);
        Assert.Equal(2, domains["scenario"].GetProperty("toolCount").GetInt32());
        Assert.NotEmpty(domains["scenario"].GetProperty("description").GetString()!);
    }

    // ---- scenario_list

    [Fact]
    public async Task ScenarioList_AnswersAPageOfTheTemplates_InIdOrder_EachItemTheServicesOwnSummary()
    {
        var expected = (await Scenarios.ListAsync(Ct)).OrderBy(scenario => scenario.Id, StringComparer.Ordinal).ToList();
        Assert.True(expected.Count >= 2, "the catalog should hold at least two scenarios to page over");

        var page = await CallAsync(ListTool, []);

        Assert.Equal(25, page.GetProperty("limit").GetInt32());
        Assert.Equal(expected.Count, page.GetProperty("total").GetInt32());
        Assert.False(page.GetProperty("hasMore").GetBoolean());
        Assert.False(page.TryGetProperty("message", out _), "a page with items has nothing to explain");
        var items = page.GetProperty("items").EnumerateArray().ToList();
        Assert.Equal(expected.Select(scenario => scenario.Id), items.Select(Id));
        for (var index = 0; index < items.Count; index++)
        {
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(items[index].GetRawText()), ToNode(expected[index])), $"the item for {expected[index].Id} differs from the service's summary");
        }
    }

    [Fact]
    public async Task ScenarioList_WalkedOneScenarioAtATime_ReturnsEveryScenarioOnce_InIdOrder()
    {
        var all = (await Scenarios.ListAsync(Ct)).Select(scenario => scenario.Id).Order(StringComparer.Ordinal).ToList();

        var walked = new List<string>();
        string? cursor = null;
        for (var calls = 0; calls <= all.Count + 1; calls++)
        {
            var page = await CallAsync(ListTool, cursor is null ? new() { ["limit"] = 1 } : new() { ["limit"] = 1, ["cursor"] = cursor });
            walked.AddRange(page.GetProperty("items").EnumerateArray().Select(Id));
            if (!page.GetProperty("hasMore").GetBoolean())
            {
                Assert.False(page.TryGetProperty("nextCursor", out _), "the last page offers no cursor");
                break;
            }

            cursor = page.GetProperty("nextCursor").GetString();
        }

        Assert.Equal(all, walked);
    }

    [Fact]
    public async Task ScenarioList_ABadLimitOrCursor_IsRefusedAsValidation_AndACursorOfAnotherToolIsRefused()
    {
        var other = (await demo.Client.CallToolAsync("stage_module_list", new Dictionary<string, object?> { ["limit"] = 1 }, cancellationToken: Ct)).Content.OfType<TextContentBlock>().Single().Text;
        using var document = JsonDocument.Parse(other);

        Assert.Equal("VALIDATION: limit must be between 1 and 100.", await CallFailingAsync(ListTool, new() { ["limit"] = 0 }));
        Assert.Equal("VALIDATION: limit must be between 1 and 100.", await CallFailingAsync(ListTool, new() { ["limit"] = 101 }));
        Assert.StartsWith("VALIDATION: cursor isn't valid.", await CallFailingAsync(ListTool, new() { ["cursor"] = "not-a-cursor" }), StringComparison.Ordinal);
        Assert.Equal(AnotherSearch, await CallFailingAsync(ListTool, new() { ["cursor"] = document.RootElement.GetProperty("nextCursor").GetString() }));
    }

    [Fact]
    public async Task ScenarioList_AnEmptyCatalog_SaysSo()
    {
        var scenarios = new Mock<IScenarioService>(MockBehavior.Strict);
        scenarios.Setup(service => service.ListAsync(It.IsAny<CancellationToken>())).ReturnsAsync([]);

        var page = await ScenarioTools.ListScenarios(scenarios.Object, ct: Ct);

        Assert.Empty(page.Items);
        Assert.Equal(ScenarioMessages.NoScenarios, page.Message);
    }

    // ---- scenario_resolve

    [Fact]
    public async Task ScenarioResolve_ASeed_AnswersWithTheSummaryTheCostMetersAndEveryRowAsPages_AsTheServiceResolvesIt()
    {
        var resolution = await Scenarios.ResolveAsync("ransomware-response", ScanCellTypes.Forensic, ct: Ct);

        var reply = await CallAsync(ResolveTool, new() { ["scenarioId"] = "ransomware-response", ["cellType"] = " Forensic ", ["limit"] = 100 });

        Assert.Equal(("ransomware-response", resolution.Scenario.Title), (reply.GetProperty("scenario").GetProperty("id").GetString(), reply.GetProperty("scenario").GetProperty("title").GetString()));
        Assert.Equal(ScanCellTypes.Forensic, reply.GetProperty("cellType").GetString());
        Assert.True(reply.GetProperty("applicable").GetBoolean());
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(reply.GetProperty("summary").GetRawText()), ToNode(resolution.Plan.Summary)));
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(reply.GetProperty("suggestions").GetRawText()), ToNode(resolution.Suggestions.Take(StageViewLimits.Suggestions))));
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(reply.GetProperty("warnings").GetRawText()), ToNode(resolution.Warnings.Take(StageViewLimits.Warnings))));
        Assert.Equal(Math.Max(0, resolution.Suggestions.Count - StageViewLimits.Suggestions), reply.GetProperty("suggestionsOmitted").GetInt32());
        Assert.Equal(Math.Max(0, resolution.Warnings.Count - StageViewLimits.Warnings), reply.GetProperty("warningsOmitted").GetInt32());
        var rows = reply.GetProperty("rows");
        var items = rows.GetProperty("items").EnumerateArray().ToList();
        // The rows of the plan, and the rows of the modules that the scenario names and the catalog has no descriptor for.
        var expectedRows = resolution.Plan.Rows.Count + resolution.Diff.Count(diff => !resolution.Plan.Rows.Any(plan => plan.Stage == diff.Stage && plan.Id == diff.Module));
        Assert.Equal(expectedRows, rows.GetProperty("total").GetInt32());
        AssertStageThenIdOrder(items);
        var byKey = items.ToDictionary(row => (row.GetProperty("stage").GetString()!, Id(row)));
        foreach (var plan in resolution.Plan.Rows)
        {
            var row = byKey[(plan.Stage, plan.Id)];
            Assert.Equal(plan.WillRun, row.GetProperty("willRun").GetBoolean());
            Assert.Equal(plan.SkipReason, row.TryGetProperty("skipReason", out var skip) ? skip.GetString() : null);
            Assert.Equal(plan.EstimatedCost.Estimate, row.GetProperty("estimatedCost").GetProperty("estimate").GetString());
        }

        foreach (var diff in resolution.Diff)
        {
            var row = byKey[(diff.Stage, diff.Module)];
            Assert.Equal(diff.Change, row.GetProperty("change").GetString());
            Assert.Equal(diff.Reason, row.TryGetProperty("reason", out var reason) ? reason.GetString() : null);
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(row.GetProperty("before").GetRawText()), ToNode(diff.Before)), $"before of {diff.Module}");
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(row.GetProperty("after").GetRawText()), ToNode(diff.After)), $"after of {diff.Module}");
        }

        Assert.All(items.Where(row => !resolution.Diff.Any(diff => diff.Module == Id(row))), row => Assert.False(row.TryGetProperty("change", out _), $"{Id(row)} is not named by the scenario"));
    }

    [Fact]
    public async Task ScenarioResolve_TheRowsWalkedOneAtATime_AreEveryRowOnce_InStageThenIdOrder()
    {
        var all = await WalkAsync(new() { ["scenarioId"] = "scheduled-validation-drill", ["cellType"] = ScanCellTypes.ValidationTwin, ["limit"] = 100 });
        var expected = all.Select(row => (StageNames.OrderOf(row.GetProperty("stage").GetString()), Id(row))).ToList();

        var walked = await WalkAsync(new() { ["scenarioId"] = "scheduled-validation-drill", ["cellType"] = ScanCellTypes.ValidationTwin, ["limit"] = 7 });

        Assert.Equal(expected, walked.Select(row => (StageNames.OrderOf(row.GetProperty("stage").GetString()), Id(row))));
        AssertStageThenIdOrder(walked);
        Assert.Equal(expected.Count, expected.Distinct().Count());
        Assert.True(expected.Count >= 20);
    }

    [Fact]
    public async Task ScenarioResolve_AnExplicitEntryOfAStoredManifest_IsAConflictThatWins()
    {
        // A module that the scenario applies (most modules of the real catalog are not available yet, so most entries are not applied), and a manifest that
        // says the opposite of the scenario's entry for it.
        var template = await Scenarios.GetAsync("ransomware-response", Ct);
        var applied = (await Scenarios.ResolveAsync("ransomware-response", ScanCellTypes.Forensic, ct: Ct)).Diff.First(diff => diff.Change != ScenarioChanges.NotApplied);
        var scenarioSays = template.Entries.Single(candidate => candidate.Id == applied.Module).Entry.GetProperty("enabled").GetBoolean();
        var manifestSays = (!scenarioSays).ToString().ToLowerInvariant();
        var entry = applied.Stage is ScoreStages.Integrity or ScoreStages.Functional
            ? $"  validation:\n    {applied.Stage}:\n      {applied.Module}:\n        enabled: {manifestSays}\n"
            : $"  modules:\n    {applied.Module}:\n      enabled: {manifestSays}\n";
        var manifest = await demo.Services.GetRequiredService<IManifestService>().CreateAsync("cust-contoso", $"Scenario tools {Guid.NewGuid():N}", Recovery + "spec:\n" + entry, Ct);
        var resolution = await Scenarios.ResolveAsync("ransomware-response", ScanCellTypes.Forensic, manifest.Id, Ct);

        var rows = await WalkAsync(new() { ["scenarioId"] = "ransomware-response", ["cellType"] = ScanCellTypes.Forensic, ["manifestId"] = manifest.Id, ["limit"] = 100 });

        var conflict = rows.Single(row => Id(row) == applied.Module);
        Assert.Equal("conflict", conflict.GetProperty("change").GetString());
        Assert.Equal("explicit-manifest-entry", conflict.GetProperty("reason").GetString());
        Assert.Contains(resolution.Diff, diff => diff.Module == applied.Module && diff.Change == ScenarioChanges.Conflict);
    }

    [Fact]
    public async Task ScenarioResolve_ACellTypeTheScenarioIsNotFor_IsNotApplicable_AndEveryNamedRowSaysWhy()
    {
        var template = await Scenarios.GetAsync("compliance-audit-drill", Ct);
        var cellType = ScanCellTypes.All.First(candidate => !template.AppliesTo.Contains(candidate));

        var rows = await WalkAsync(new() { ["scenarioId"] = "compliance-audit-drill", ["cellType"] = cellType, ["limit"] = 100 });
        var reply = await CallAsync(ResolveTool, new() { ["scenarioId"] = "compliance-audit-drill", ["cellType"] = cellType });

        Assert.False(reply.GetProperty("applicable").GetBoolean());
        var named = rows.Where(row => row.TryGetProperty("change", out _)).ToList();
        Assert.Equal(template.Entries.Count, named.Count);
        Assert.All(named, row => Assert.Equal(("not-applied", "cell-type-not-applicable"), (row.GetProperty("change").GetString(), row.GetProperty("reason").GetString())));
        Assert.Equal(template.Entries.Count, reply.GetProperty("summary").GetProperty("notApplied").GetInt32());
    }

    [Fact]
    public async Task ScenarioResolve_BadArgumentsAreRefused_AnUnknownScenarioOrManifestIsNotFound_AndACursorOfAnotherSearchIsRefused()
    {
        Assert.Equal("NOT_FOUND: Scenario 'no-such-scenario' not found.", await CallFailingAsync(ResolveTool, new() { ["scenarioId"] = "no-such-scenario", ["cellType"] = ScanCellTypes.Forensic }));
        Assert.StartsWith("VALIDATION: scenarioId must be 1 to 128 characters", await CallFailingAsync(ResolveTool, new() { ["scenarioId"] = "bad id", ["cellType"] = ScanCellTypes.Forensic }), StringComparison.Ordinal);
        Assert.StartsWith("VALIDATION: Unknown CELL type 'mainframe'", await CallFailingAsync(ResolveTool, new() { ["scenarioId"] = "ransomware-response", ["cellType"] = "mainframe" }), StringComparison.Ordinal);
        Assert.Equal("NOT_FOUND: Manifest 'mfst-none' not found.", await CallFailingAsync(ResolveTool, new() { ["scenarioId"] = "ransomware-response", ["cellType"] = ScanCellTypes.Forensic, ["manifestId"] = "mfst-none" }));
        Assert.StartsWith("VALIDATION: manifestId must be 1 to 128 characters", await CallFailingAsync(ResolveTool, new() { ["scenarioId"] = "ransomware-response", ["cellType"] = ScanCellTypes.Forensic, ["manifestId"] = "bad id" }), StringComparison.Ordinal);
        Assert.Equal("VALIDATION: limit must be between 1 and 100.", await CallFailingAsync(ResolveTool, new() { ["scenarioId"] = "ransomware-response", ["cellType"] = ScanCellTypes.Forensic, ["limit"] = 101 }));
        var cursor = (await CallAsync(ResolveTool, new() { ["scenarioId"] = "ransomware-response", ["cellType"] = ScanCellTypes.Forensic, ["limit"] = 1 })).GetProperty("rows").GetProperty("nextCursor").GetString()!;
        Assert.Equal(AnotherSearch, await CallFailingAsync(ResolveTool, new() { ["scenarioId"] = "compliance-audit-drill", ["cellType"] = ScanCellTypes.Forensic, ["cursor"] = cursor }));
        Assert.Equal(AnotherSearch, await CallFailingAsync(ResolveTool, new() { ["scenarioId"] = "ransomware-response", ["cellType"] = ScanCellTypes.Analytics, ["cursor"] = cursor }));
    }

    [Fact]
    public async Task ScenarioResolve_NeverChangesAManifest_NorAnythingTheScenarioServiceHolds()
    {
        var manifests = demo.Services.GetRequiredService<IManifestService>();
        var seeded = DemoScenarios.All(DateTimeOffset.UtcNow).First(scenario => scenario.Id == "default").Manifests[0];
        var before = JsonSerializer.Serialize(new { manifest = await manifests.GetByIdAsync(seeded.Id, Ct), scenarios = await Scenarios.ListAsync(Ct) });

        await CallAsync(ResolveTool, new() { ["scenarioId"] = "ransomware-response", ["cellType"] = ScanCellTypes.Forensic, ["manifestId"] = seeded.Id });
        await CallAsync(ListTool, []);

        Assert.Equal(before, JsonSerializer.Serialize(new { manifest = await manifests.GetByIdAsync(seeded.Id, Ct), scenarios = await Scenarios.ListAsync(Ct) }));
    }

    // ---- what the tool does before and after it reads

    [Fact]
    public async Task BothTools_RefuseABadLimitOrCursor_BeforeTheyReadTheService()
    {
        var scenarios = new Mock<IScenarioService>(MockBehavior.Strict);

        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => ScenarioTools.ListScenarios(scenarios.Object, limit: 0, ct: Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => ScenarioTools.ListScenarios(scenarios.Object, cursor: "not-a-cursor", ct: Ct));
        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => ScenarioTools.ResolveScenario(scenarios.Object, "ransomware-response", ScanCellTypes.Forensic, limit: 101, ct: Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => ScenarioTools.ResolveScenario(scenarios.Object, "ransomware-response", ScanCellTypes.Forensic, cursor: "not-a-cursor", ct: Ct));

        scenarios.VerifyNoOtherCalls();
    }

    [Fact]
    public async Task ScenarioList_PutsItsListInIdOrder_WhateverOrderTheServiceAnswersIn()
    {
        var scenarios = new Mock<IScenarioService>(MockBehavior.Strict);
        scenarios.Setup(service => service.ListAsync(It.IsAny<CancellationToken>())).ReturnsAsync(
            [.. UnorderedIds.Select(id => new ScenarioSummary { Id = id, Title = id, Purpose = "A purpose.", AppliesTo = [ScanCellTypes.Forensic], Stages = [], ModuleCount = 0 })]);

        var page = await ScenarioTools.ListScenarios(scenarios.Object, ct: Ct);

        Assert.Equal(["alpha", "mid", "zeta"], page.Items.Select(item => item.Id));
    }

    [Fact]
    public async Task ScenarioResolve_CutsTheSuggestionsAndTheWarningsAtTheirCaps_AndSaysHowManyWereLeftOut()
    {
        var resolution = Resolution(
            diff: [],
            plan: [],
            suggestions: [.. Enumerable.Range(0, 12).Select(index => new ScenarioSuggestion($"spec.suggestion{index}", "value"))],
            warnings: [.. Enumerable.Range(0, 30).Select(index => $"Warning {index:D2}.")]);
        var scenarios = new Mock<IScenarioService>(MockBehavior.Strict);
        scenarios.Setup(service => service.ResolveAsync("ransomware-response", ScanCellTypes.Forensic, null, It.IsAny<CancellationToken>())).ReturnsAsync(resolution);

        var reply = await ScenarioTools.ResolveScenario(scenarios.Object, "ransomware-response", ScanCellTypes.Forensic, ct: Ct);

        Assert.Equal((StageViewLimits.Suggestions, 2), (reply.Suggestions.Count, reply.SuggestionsOmitted));
        Assert.Equal((StageViewLimits.Warnings, 5), (reply.Warnings.Count, reply.WarningsOmitted));
        Assert.Equal(Enumerable.Range(0, 25).Select(index => $"Warning {index:D2}."), reply.Warnings);
        Assert.Empty(reply.Rows.Items);
        Assert.False(string.IsNullOrWhiteSpace(reply.Rows.Message));
    }

    [Fact]
    public async Task ScenarioResolve_PutsItsRowsInStageThenIdOrder_WhateverOrderTheServiceAnswersIn_AndKeepsTheRowOfAModuleTheCatalogDoesNotHave()
    {
        var plan = new[] { Plan("score", "b-module"), Plan("protect", "z-module"), Plan("protect", "a-module"), Plan("scan", "m-module") };
        var diff = new[]
        {
            Diff("score", "b-module", ScenarioChanges.Added),
            Diff("protect", "ghost-module", ScenarioChanges.NotApplied, ScenarioReasons.NotInCatalog),
            Diff("protect", "a-module", ScenarioChanges.Changed),
        };
        var scenarios = new Mock<IScenarioService>(MockBehavior.Strict);
        scenarios.Setup(service => service.ResolveAsync("custom", ScanCellTypes.Forensic, null, It.IsAny<CancellationToken>())).ReturnsAsync(Resolution(diff, plan, [], []));

        var reply = await ScenarioTools.ResolveScenario(scenarios.Object, "custom", ScanCellTypes.Forensic, limit: 100, ct: Ct);

        Assert.Equal([("protect", "a-module"), ("protect", "ghost-module"), ("protect", "z-module"), ("scan", "m-module"), ("score", "b-module")], reply.Rows.Items.Select(row => (row.Stage, row.Id)));
        var ghost = reply.Rows.Items.Single(row => row.Id == "ghost-module");
        Assert.Equal((false, ScenarioReasons.NotInCatalog, ScenarioChanges.NotApplied), (ghost.WillRun, ghost.SkipReason, ghost.Change));
        Assert.Null(ghost.Mode);
        Assert.Null(ghost.EstimatedCost);
        var changed = reply.Rows.Items.Single(row => row.Id == "a-module");
        Assert.Equal(ScenarioChanges.Changed, changed.Change);
        Assert.NotNull(changed.EstimatedCost);
        Assert.Null(reply.Rows.Items.Single(row => row.Id == "z-module").Change);
    }

    // ---- helpers

    private static ScenarioPlanRow Plan(string stage, string id) => new()
    {
        Stage = stage,
        Id = id,
        WillRun = false,
        SkipReason = StageProfileReasons.Disabled,
        Mode = ScanModes.Advisory,
        Required = false,
        Maturity = StageMaturities.Ga,
        Tier = "P1",
        Native = true,
        Prerequisites = [],
        EstimatedCost = new ScenarioEstimatedCost(ScenarioBillingModels.None, "none", "Nothing.", ScenarioEstimates.None),
    };

    private static ScenarioDiffRow Diff(string stage, string module, string change, string? reason = null)
    {
        var state = new ScenarioRowState { Enabled = false, Mode = ScanModes.Advisory, Required = false, Options = new Dictionary<string, JsonElement>(), Source = StageProfileSources.Default };
        return new ScenarioDiffRow { Stage = stage, Module = module, Change = change, Before = state, After = state, Reason = reason };
    }

    private static ScenarioResolution Resolution(ScenarioDiffRow[] diff, ScenarioPlanRow[] plan, ScenarioSuggestion[] suggestions, string[] warnings) => new()
    {
        SchemaVersion = ScenarioResolution.CurrentSchemaVersion,
        Scenario = new ScenarioReference("custom", "Custom"),
        CellType = ScanCellTypes.Forensic,
        Applicable = true,
        Diff = diff,
        Plan = new ScenarioPlan(plan, new ScenarioPlanSummary(0, plan.Length, 0, 0, new ScenarioBillingCounts(0, 0, plan.Length))),
        Suggestions = suggestions,
        Warnings = warnings,
    };

    private static string Id(JsonElement item) => item.GetProperty("id").GetString()!;

    private static void AssertStageThenIdOrder(IReadOnlyList<JsonElement> rows)
    {
        var keys = rows.Select(row => (Order: StageNames.OrderOf(row.GetProperty("stage").GetString()), Id: Id(row))).ToList();
        Assert.Equal(keys.OrderBy(key => key.Order).ThenBy(key => key.Id, StringComparer.Ordinal), keys);
    }

    // What the MCP endpoint sends for a value: the options the SDK serializes a tool's answer with.
    private static JsonNode? ToNode<T>(T value) => JsonSerializer.SerializeToNode(value, McpJsonUtilities.DefaultOptions);

    // Every row of a resolution, a page at a time.
    private async Task<List<JsonElement>> WalkAsync(Dictionary<string, object?> arguments)
    {
        var rows = new List<JsonElement>();
        var call = new Dictionary<string, object?>(arguments);
        for (var calls = 0; calls < 200; calls++)
        {
            var page = (await CallAsync(ResolveTool, call)).GetProperty("rows");
            rows.AddRange(page.GetProperty("items").EnumerateArray());
            if (!page.GetProperty("hasMore").GetBoolean())
            {
                return rows;
            }

            call["cursor"] = page.GetProperty("nextCursor").GetString();
        }

        throw new InvalidOperationException("The rows did not end.");
    }

    private async Task<JsonElement> CallAsync(string tool, Dictionary<string, object?> arguments)
    {
        var response = await demo.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);

        Assert.True(response.IsError != true, $"{tool} failed: {Text(response)}");
        using var document = JsonDocument.Parse(Text(response));
        return document.RootElement.Clone();
    }

    private async Task<string> CallFailingAsync(string tool, Dictionary<string, object?> arguments)
    {
        var response = await demo.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);

        Assert.True(response.IsError, $"{tool} should have failed, and answered: {Text(response)}");
        return Text(response);
    }

    private static string Text(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));

    // A decision, concern, clarification, contract or criterion id of a plan: none may reach a description a caller reads.
    [GeneratedRegex(@"\b(?:D|DC|C|CL|AC|SPEC)-\d+\b", RegexOptions.CultureInvariant)]
    private static partial Regex PlanningId();
}
