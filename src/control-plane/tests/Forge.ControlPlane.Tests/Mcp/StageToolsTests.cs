using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Mcp.Tools;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Services;
using Microsoft.AspNetCore.Authorization;
using Microsoft.Extensions.DependencyInjection;
using ModelContextProtocol;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// The stage, protection and evidence tools: <c>stage_module_list</c>, <c>stage_module_get</c>,
/// <c>stage_profile_resolve</c>, <c>protection_posture_get</c>, <c>dr_run_evidence</c> and <c>dr_recoverability_list</c>. Through the real MCP endpoint of one
/// demo host each of them reads and nothing more, answers a page or one bounded object, says what it looked for when there is nothing to show, says where a
/// recorded result comes from, and refuses what it cannot use with a code and a message. A strict mock proves that a bad <c>limit</c> or <c>cursor</c> is
/// refused before any service is read, and that a list is in the order its description gives whatever order the service answers in. Every expectation about
/// the data is read from the services at run time.
/// </summary>
public sealed partial class StageToolsTests(McpErrorContractTests.DemoHost demo) : IClassFixture<McpErrorContractTests.DemoHost>
{
    private const string ListTool = "stage_module_list";
    private const string GetTool = "stage_module_get";
    private const string ProfileTool = "stage_profile_resolve";
    private const string PostureTool = "protection_posture_get";
    private const string EvidenceTool = "dr_run_evidence";
    private const string RecoverabilityTool = "dr_recoverability_list";

    private const string Recovery = "recovery:\n  mode: basic\n  regions: [primary]\n";

    // What an answer about one thing may weigh before it is an unbounded surface.
    private const int MaxAnswerBytes = 10 * 1024;

    private static readonly string[] ToolNames = [ListTool, GetTool, ProfileTool, PostureTool, EvidenceTool, RecoverabilityTool];

    private static readonly IReadOnlyList<Operation> SeededOperations = DemoScenarios.All(DateTimeOffset.UtcNow).First(scenario => scenario.Id == "default").Operations;

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private IStageModuleCatalogService Catalog => demo.Services.GetRequiredService<IStageModuleCatalogService>();

    private static Task<IReadOnlyList<StageModuleSummary>> NoModules() => Task.FromResult<IReadOnlyList<StageModuleSummary>>([]);

    // ---- what the server lists

    [Fact]
    public async Task TheSixTools_AreListed_EachReadOnly_AndNoDescriptionCarriesAPlanningId()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(tool => tool.Name, StringComparer.Ordinal);

        Assert.All(ToolNames, name => Assert.True(tools.ContainsKey(name), $"{name} is not listed"));
        Assert.All(ToolNames, name => Assert.True(tools[name].ProtocolTool.Annotations?.ReadOnlyHint, $"{name} must be marked read-only"));
        foreach (var name in ToolNames)
        {
            var descriptions = new List<string> { tools[name].Description };
            descriptions.AddRange(tools[name].ProtocolTool.InputSchema.GetProperty("properties").EnumerateObject()
                .Select(parameter => parameter.Value.TryGetProperty("description", out var description) ? description.GetString()! : string.Empty));
            Assert.All(descriptions, description => Assert.DoesNotMatch(PlanningId(), description));
            Assert.All(descriptions.Skip(1), description => Assert.NotEmpty(description));
        }
    }

    [Fact]
    public async Task PlatformCapabilities_CountsTheStageAndProtectionDomains_FromWhatIsRegistered()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).Select(tool => tool.Name).ToList();

        var capabilities = await CallAsync("platform_capabilities", []);

        var domains = capabilities.GetProperty("toolDomains").EnumerateArray().ToDictionary(domain => domain.GetProperty("domain").GetString()!, StringComparer.Ordinal);
        Assert.Equal(tools.Count, capabilities.GetProperty("totalTools").GetInt32());
        foreach (var domain in new[] { "stage", "protection", "dr" })
        {
            Assert.Equal(tools.Count(name => name.StartsWith(domain + "_", StringComparison.Ordinal)), domains[domain].GetProperty("toolCount").GetInt32());
            Assert.NotEmpty(domains[domain].GetProperty("description").GetString()!);
        }

        Assert.Equal(3, domains["stage"].GetProperty("toolCount").GetInt32());
        Assert.Equal(1, domains["protection"].GetProperty("toolCount").GetInt32());
    }

    [Fact]
    public void TheParametersOfEachTool_AreThoseOfTheContract_ThePagingOnesDescribedWithTheirDefaults()
    {
        var expected = new Dictionary<string, string[]>
        {
            [ListTool] = ["stage", "maturity", "tier", "status", "limit", "cursor"],
            [GetTool] = ["stageModuleId"],
            [ProfileTool] = ["cellType", "stage", "manifestId", "limit", "cursor"],
            [PostureTool] = ["cellId"],
            [EvidenceTool] = ["operationId", "limit", "cursor"],
            [RecoverabilityTool] = ["customerId", "state", "limit", "cursor"],
        };

        foreach (var (name, parameters) in expected)
        {
            var method = ToolMethods().Single(candidate => candidate.GetCustomAttribute<McpServerToolAttribute>()!.Name == name);
            var visible = method.GetParameters().Where(parameter => parameter.ParameterType != typeof(CancellationToken) && !parameter.ParameterType.IsInterface).ToList();
            Assert.Equal(parameters, visible.Select(parameter => parameter.Name));
            Assert.True(method.GetCustomAttribute<McpServerToolAttribute>()!.ReadOnly, $"{name} is read-only");
            Assert.Equal(ForgeRoles.ReadAccess, method.DeclaringType!.GetCustomAttribute<AuthorizeAttribute>()!.Roles);
            Assert.Null(method.GetCustomAttribute<AuthorizeAttribute>());
            var limit = visible.SingleOrDefault(parameter => parameter.Name == "limit");
            if (limit is not null)
            {
                Assert.Equal(25, limit.DefaultValue);
                Assert.Equal("Most items to return in one page, from 1 to 100. Default 25.", limit.GetCustomAttribute<System.ComponentModel.DescriptionAttribute>()!.Description);
                Assert.Equal("Where the previous page stopped: the nextCursor it returned. Omit for the first page.", visible.Single(parameter => parameter.Name == "cursor").GetCustomAttribute<System.ComponentModel.DescriptionAttribute>()!.Description);
            }
        }
    }

    private static IEnumerable<MethodInfo> ToolMethods() =>
        new[] { typeof(StageTools), typeof(ProtectionTools), typeof(DrTools) }
            .SelectMany(type => type.GetMethods(BindingFlags.Public | BindingFlags.Static))
            .Where(method => method.GetCustomAttribute<McpServerToolAttribute>() is not null);

    // ---- stage_module_list

    [Fact]
    public async Task StageModuleList_AnswersAPageOfTheCatalog_InIdOrder_EachItemTheServicesOwnSummary()
    {
        var expected = (await Catalog.ListAsync(ct: Ct)).OrderBy(module => module.Id, StringComparer.Ordinal).ToList();
        Assert.True(expected.Count >= 26, "the catalog should hold more than a page of modules");

        var page = await CallAsync(ListTool, []);

        Assert.Equal(25, page.GetProperty("limit").GetInt32());
        Assert.Equal(expected.Count, page.GetProperty("total").GetInt32());
        Assert.True(page.GetProperty("hasMore").GetBoolean());
        Assert.False(page.TryGetProperty("message", out _), "a page with items has nothing to explain");
        var items = page.GetProperty("items").EnumerateArray().ToList();
        Assert.Equal(expected.Select(module => module.Id).Take(25), items.Select(Id));
        for (var index = 0; index < items.Count; index++)
        {
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(items[index].GetRawText()), ToNode(expected[index])), $"the item for {expected[index].Id} differs from the service's summary");
        }
    }

    [Fact]
    public async Task StageModuleList_EachFilterKeepsExactlyTheModulesTheCatalogKeeps_AndTheFiltersAreCombined()
    {
        var all = await Catalog.ListAsync(ct: Ct);
        var protect = all.First(module => module.Stage == "protect");

        foreach (var (name, value) in new[] { ("stage", protect.Stage), ("maturity", protect.Maturity), ("tier", protect.Tier), ("status", protect.Status) })
        {
            var page = await CallAsync(ListTool, new() { [name] = value, ["limit"] = 100 });

            var expected = (await Catalog.ListAsync(stage: name == "stage" ? value : null, maturity: name == "maturity" ? value : null, tier: name == "tier" ? value : null, status: name == "status" ? value : null, ct: Ct))
                .Select(module => module.Id).Order(StringComparer.Ordinal).ToList();
            Assert.Equal(expected, page.GetProperty("items").EnumerateArray().Select(Id));
            Assert.Equal(expected.Count, page.GetProperty("total").GetInt32());
        }

        var combined = await CallAsync(ListTool, new() { ["stage"] = $" {protect.Stage.ToUpperInvariant()} ", ["maturity"] = protect.Maturity, ["limit"] = 100 });
        Assert.Equal(
            all.Where(module => module.Stage == protect.Stage && module.Maturity == protect.Maturity).Select(module => module.Id).Order(StringComparer.Ordinal),
            combined.GetProperty("items").EnumerateArray().Select(Id));
    }

    [Fact]
    public async Task StageModuleList_NothingMatches_SaysWhatWasSearchedAndHowToWiden()
    {
        var all = await Catalog.ListAsync(ct: Ct);
        var (stage, maturity) = StageNames.All
            .SelectMany(stageName => StageMaturities.All.Select(maturityName => (stageName, maturityName)))
            .First(pair => !all.Any(module => module.Stage == pair.stageName && module.Maturity == pair.maturityName));

        var page = await CallAsync(ListTool, new() { ["stage"] = stage, ["maturity"] = maturity });

        Assert.Equal(0, page.GetProperty("items").GetArrayLength());
        Assert.Equal(0, page.GetProperty("total").GetInt32());
        Assert.Equal($"There are no stage modules with stage '{stage}' and maturity '{maturity}'. Omit stage or maturity to widen the search.", page.GetProperty("message").GetString());
    }

    [Fact]
    public async Task StageModuleList_WalkedOneModuleAtATime_ReturnsEveryModuleOnce_InIdOrder()
    {
        var all = await Catalog.ListAsync(ct: Ct);
        var stage = StageNames.All.Where(name => all.Count(module => module.Stage == name) >= 2).MinBy(name => all.Count(module => module.Stage == name))!;
        var ids = all.Where(module => module.Stage == stage).Select(module => module.Id).Order(StringComparer.Ordinal).ToList();
        Assert.True(ids.Count >= 2, "a stage should hold at least two modules to page over");

        var walked = new List<string>();
        string? cursor = null;
        for (var calls = 0; calls <= ids.Count + 1; calls++)
        {
            var page = await CallAsync(ListTool, cursor is null ? new() { ["stage"] = stage, ["limit"] = 1 } : new() { ["stage"] = stage, ["limit"] = 1, ["cursor"] = cursor });
            walked.AddRange(page.GetProperty("items").EnumerateArray().Select(Id));
            if (!page.GetProperty("hasMore").GetBoolean())
            {
                Assert.False(page.TryGetProperty("nextCursor", out _), "the last page offers no cursor");
                break;
            }

            cursor = page.GetProperty("nextCursor").GetString();
        }

        Assert.Equal(ids, walked);
    }

    [Fact]
    public async Task StageModuleList_ABadFilterLimitOrCursor_IsRefusedAsValidation_AndACursorOfAnotherSearchIsRefused()
    {
        var anotherSearch = await CallAsync(ListTool, new() { ["limit"] = 1 });
        var cursor = anotherSearch.GetProperty("nextCursor").GetString()!;

        Assert.StartsWith("VALIDATION: Unknown stage 'nowhere'", await CallFailingAsync(ListTool, new() { ["stage"] = "nowhere" }), StringComparison.Ordinal);
        Assert.StartsWith("VALIDATION: Unknown maturity", await CallFailingAsync(ListTool, new() { ["maturity"] = "gold" }), StringComparison.Ordinal);
        Assert.StartsWith("VALIDATION: Unknown tier", await CallFailingAsync(ListTool, new() { ["tier"] = "P9" }), StringComparison.Ordinal);
        Assert.StartsWith("VALIDATION: Unknown status", await CallFailingAsync(ListTool, new() { ["status"] = "soon" }), StringComparison.Ordinal);
        Assert.Equal("VALIDATION: limit must be between 1 and 100.", await CallFailingAsync(ListTool, new() { ["limit"] = 0 }));
        Assert.Equal("VALIDATION: limit must be between 1 and 100.", await CallFailingAsync(ListTool, new() { ["limit"] = 101 }));
        Assert.StartsWith("VALIDATION: cursor isn't valid.", await CallFailingAsync(ListTool, new() { ["cursor"] = "not-a-cursor" }), StringComparison.Ordinal);
        Assert.Equal(
            "VALIDATION: cursor belongs to a different search. Leave cursor out to start again with these filters.",
            await CallFailingAsync(ListTool, new() { ["stage"] = "protect", ["cursor"] = cursor }));
    }

    // ---- stage_module_get

    [Fact]
    public async Task StageModuleGet_ReturnsTheModuleWithEveryMemberOfItsDescriptor_CutAtTheCaps_AndBounded()
    {
        foreach (var summary in (await Catalog.ListAsync(ct: Ct)).Where((_, index) => index % 7 == 0))
        {
            var expected = StageModuleView.From(await Catalog.GetAsync(summary.Id, Ct));

            var (json, raw) = await CallRawAsync(GetTool, new() { ["stageModuleId"] = summary.Id });

            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(raw), ToNode(expected)), $"the answer for {summary.Id} differs from the cut view of its descriptor");
            Assert.True(Encoding.UTF8.GetByteCount(raw) <= MaxAnswerBytes, $"the answer for {summary.Id} is {Encoding.UTF8.GetByteCount(raw)} bytes");
            Assert.Equal(summary.Id, json.GetProperty("id").GetString());
            Assert.Equal(0, json.GetProperty("prerequisitesOmitted").GetInt32());
        }
    }

    [Fact]
    public async Task StageModuleGet_AnUnknownIdIsNotFound_AndAnIdThatIsNoIdentifierIsValidation()
    {
        Assert.Equal("NOT_FOUND: Stage module 'no-such-module' not found.", await CallFailingAsync(GetTool, new() { ["stageModuleId"] = "no-such-module" }));
        Assert.Equal(
            "VALIDATION: stageModuleId must be 1 to 128 characters: letters, digits and . _ : -, starting with a letter or digit.",
            await CallFailingAsync(GetTool, new() { ["stageModuleId"] = "bad id" }));
        Assert.StartsWith("VALIDATION: stageModuleId", await CallFailingAsync(GetTool, new() { ["stageModuleId"] = " " }), StringComparison.Ordinal);
    }

    [Fact]
    public void StageModuleView_CutsEveryNestedListAtItsCap_AndSaysHowManyWereLeftOut()
    {
        var detail = StageFixtures.Service().Modules[0] with
        {
            Options = new ScanModuleOptions(
                Json("{" + string.Join(",", Enumerable.Range(0, 60).Select(index => $"\"o{index:D2}\":{index}")) + "}"),
                Json("{\"type\":\"object\",\"properties\":{" + string.Join(",", Enumerable.Range(0, 60).Select(index => $"\"o{index:D2}\":{{\"type\":\"integer\"}}")) + "}}")),
            Prerequisites = [.. Enumerable.Range(0, 30).Select(index => new ScanPrerequisite($"p{index}", "customer-config", "A prerequisite.", null))],
            Egress = [.. Enumerable.Range(0, 30).Select(index => $"host{index}.example.org")],
            IdentityRoles = [.. Enumerable.Range(0, 12).Select(index => new ScanIdentityRole("rbac", $"Role {index}", "subscription", null, "A reason."))],
            Docs = [.. Enumerable.Range(0, 12).Select(index => $"doc-{index}")],
        };

        var view = StageModuleView.From(detail);

        Assert.Equal((25, 5), (view.Prerequisites.Count, view.PrerequisitesOmitted));
        Assert.Equal((25, 5), (view.Egress.Count, view.EgressOmitted));
        Assert.Equal((10, 2), (view.IdentityRoles.Count, view.IdentityRolesOmitted));
        Assert.Equal((10, 2), (view.Docs.Count, view.DocsOmitted));
        Assert.Equal(10, view.Options.Omitted);
        Assert.Equal(Enumerable.Range(0, 50).Select(index => $"o{index:D2}"), view.Options.Defaults.EnumerateObject().Select(option => option.Name));
        Assert.Equal(Enumerable.Range(0, 50).Select(index => $"o{index:D2}"), view.Options.Schema.GetProperty("properties").EnumerateObject().Select(option => option.Name));
        Assert.Equal("object", view.Options.Schema.GetProperty("type").GetString());
        Assert.Equal(["p0", "p1"], view.Prerequisites.Take(2).Select(prerequisite => prerequisite.Id));
        var within = StageModuleView.From(StageFixtures.Service().Modules[0]);
        Assert.Equal((0, 0, 0, 0, 0), (within.PrerequisitesOmitted, within.EgressOmitted, within.IdentityRolesOmitted, within.DocsOmitted, within.Options.Omitted));
    }

    // ---- stage_profile_resolve

    [Fact]
    public async Task StageProfileResolve_AnswersAPageOfTheRowsOfTheStage_InIdOrder_AsTheResolverGivesThem()
    {
        var resolver = demo.Services.GetRequiredService<StageProfileResolver>();
        var expected = resolver.Resolve(ScanCellTypes.ValidationTwin, ScoreStages.Scan).OrderBy(row => row.Id, StringComparer.Ordinal).ToList();
        Assert.True(expected.Count >= 2, "stage scan should hold at least two modules, so a page of one has a cursor");

        var page = await CallAsync(ProfileTool, new() { ["cellType"] = " Validation-Twin ", ["stage"] = "SCAN" });

        Assert.Equal(expected.Count, page.GetProperty("total").GetInt32());
        var items = page.GetProperty("items").EnumerateArray().ToList();
        Assert.Equal(expected.Select(row => row.Id).Take(25), items.Select(Id));
        for (var index = 0; index < items.Count; index++)
        {
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(items[index].GetRawText()), ToNode(expected[index])), $"the row for {expected[index].Id} differs from the resolver's");
        }

        var one = await CallAsync(ProfileTool, new() { ["cellType"] = ScanCellTypes.ValidationTwin, ["stage"] = ScoreStages.Scan, ["limit"] = 1 });
        Assert.True(one.GetProperty("hasMore").GetBoolean());
        Assert.False(string.IsNullOrEmpty(one.GetProperty("nextCursor").GetString()));
    }

    [Fact]
    public async Task StageProfileResolve_AStoredManifest_LaysItsEntriesOverTheDefaults()
    {
        var defaults = (await CallAsync(ProfileTool, new() { ["cellType"] = ScanCellTypes.ValidationTwin, ["stage"] = ScoreStages.Protect, ["limit"] = 100 })).GetProperty("items").EnumerateArray().ToList();
        var flipped = defaults.First(row => !row.GetProperty("enabled").GetBoolean());
        var manifest = await demo.Services.GetRequiredService<IManifestService>().CreateAsync(
            "cust-contoso",
            $"Stage tools {Guid.NewGuid():N}",
            Recovery + $"spec:\n  modules:\n    {Id(flipped)}:\n      enabled: true\n      mode: advisory\n",
            Ct);

        var page = await CallAsync(ProfileTool, new() { ["cellType"] = ScanCellTypes.ValidationTwin, ["stage"] = ScoreStages.Protect, ["manifestId"] = manifest.Id, ["limit"] = 100 });

        var rows = page.GetProperty("items").EnumerateArray().ToDictionary(Id, StringComparer.Ordinal);
        Assert.True(rows[Id(flipped)].GetProperty("enabled").GetBoolean());
        Assert.Equal("manifest", rows[Id(flipped)].GetProperty("source").GetString());
        Assert.Equal(defaults.Count, rows.Count);
        Assert.All(rows.Where(pair => pair.Key != Id(flipped)), pair => Assert.Equal("default", pair.Value.GetProperty("source").GetString()));
    }

    [Fact]
    public async Task StageProfileResolve_BadArgumentsAreRefused_AnUnknownManifestIsNotFound_AndAnEmptyStageSaysSo()
    {
        Assert.StartsWith("VALIDATION: Unknown CELL type 'mainframe'", await CallFailingAsync(ProfileTool, new() { ["cellType"] = "mainframe", ["stage"] = "protect" }), StringComparison.Ordinal);
        Assert.StartsWith("VALIDATION: Unknown stage 'nowhere'", await CallFailingAsync(ProfileTool, new() { ["cellType"] = ScanCellTypes.Forensic, ["stage"] = "nowhere" }), StringComparison.Ordinal);
        Assert.StartsWith("VALIDATION: manifestId must be 1 to 128 characters", await CallFailingAsync(ProfileTool, new() { ["cellType"] = ScanCellTypes.Forensic, ["stage"] = "protect", ["manifestId"] = "bad id" }), StringComparison.Ordinal);
        Assert.Equal("NOT_FOUND: Manifest 'mfst-none' not found.", await CallFailingAsync(ProfileTool, new() { ["cellType"] = ScanCellTypes.Forensic, ["stage"] = "protect", ["manifestId"] = "mfst-none" }));
        Assert.Equal("VALIDATION: limit must be between 1 and 100.", await CallFailingAsync(ProfileTool, new() { ["cellType"] = ScanCellTypes.Forensic, ["stage"] = "protect", ["limit"] = 0 }));
        var cursor = (await CallAsync(ProfileTool, new() { ["cellType"] = ScanCellTypes.Forensic, ["stage"] = "protect", ["limit"] = 1 })).GetProperty("nextCursor").GetString()!;
        Assert.Equal(
            "VALIDATION: cursor belongs to a different search. Leave cursor out to start again with these filters.",
            await CallFailingAsync(ProfileTool, new() { ["cellType"] = ScanCellTypes.Forensic, ["stage"] = "deploy", ["cursor"] = cursor }));
    }

    // ---- protection_posture_get

    [Fact]
    public async Task ProtectionPostureGet_AnswersWithTheSamplePostureOfTheDemo_OrSaysWhatIsMissing_AndAlwaysWhereItComesFrom()
    {
        var results = demo.Services.GetRequiredService<IStageResultsService>();
        var cells = SeededOperations.Select(operation => operation.CellId).Distinct(StringComparer.Ordinal).ToList();
        var withPosture = new List<string>();
        var without = new List<string>();
        foreach (var cell in cells)
        {
            ((await results.GetProtectionPostureAsync(cell, Ct)).Posture is null ? without : withPosture).Add(cell);
        }

        Assert.NotEmpty(withPosture);
        var answered = await CallAsync(PostureTool, new() { ["cellId"] = withPosture[0] });
        Assert.Equal("demo", answered.GetProperty("dataSource").GetString());
        Assert.Equal(withPosture[0], answered.GetProperty("posture").GetProperty("cellId").GetString());
        Assert.True(answered.GetProperty("posture").GetProperty("vaults").GetArrayLength() <= StageViewLimits.Vaults);
        Assert.True(answered.GetProperty("posture").GetProperty("findings").GetArrayLength() <= StageViewLimits.Findings);
        Assert.False(answered.TryGetProperty("message", out _));
        if (without.Count > 0)
        {
            var empty = await CallAsync(PostureTool, new() { ["cellId"] = without[0] });
            Assert.False(empty.TryGetProperty("posture", out _));
            Assert.Equal(StageResultsMessages.NoSamplePosture, empty.GetProperty("message").GetString());
            Assert.Equal("demo", empty.GetProperty("dataSource").GetString());
        }
    }

    [Fact]
    public async Task ProtectionPostureGet_ABadIdIsValidation_BeforeAnythingIsRead()
    {
        Assert.StartsWith("VALIDATION: cellId must be 1 to 128 characters", await CallFailingAsync(PostureTool, new() { ["cellId"] = "bad id" }), StringComparison.Ordinal);
        Assert.StartsWith("VALIDATION: cellId", await CallFailingAsync(PostureTool, new() { ["cellId"] = "" }), StringComparison.Ordinal);
    }

    [Fact]
    public async Task ProtectionPostureGet_CutsTheVaultsAndTheFindingsAtTheirCaps_AndSaysHowManyWereLeftOut()
    {
        var posture = new ProtectionPostureView
        {
            CellId = "cell-1",
            Items = new PostureItemsView(40, 30, 5, null),
            Vaults = [.. Enumerable.Range(0, 30).Select(index => new PostureVaultView { Id = $"vault-{index:D2}", Type = "recovery-services-vault" })],
            VaultsOmitted = 3,
            Findings = [.. Enumerable.Range(0, 30).Select(index => new PostureFindingView($"finding-{index:D2}", ScanFindingSeverities.Low, "backup", "A finding."))],
        };
        var results = new Mock<IStageResultsService>(MockBehavior.Strict);
        results.Setup(service => service.GetProtectionPostureAsync("cell-1", It.IsAny<CancellationToken>())).ReturnsAsync(new ProtectionPostureResult(posture, null, ScanResultsSources.Workspace));

        var answer = await ProtectionTools.GetProtectionPosture(results.Object, "cell-1", Ct);

        Assert.Equal(ScanResultsSources.Workspace, answer.DataSource);
        Assert.Equal((25, 8), (answer.Posture!.Vaults.Count, answer.Posture.VaultsOmitted));
        Assert.Equal((25, 5), (answer.Posture.Findings.Count, answer.Posture.FindingsOmitted));
        Assert.Equal(Enumerable.Range(0, 25).Select(index => $"vault-{index:D2}"), answer.Posture.Vaults.Select(vault => vault.Id));
        Assert.Equal(30, posture.Vaults.Count);
    }

    // ---- dr_recoverability_list

    [Fact]
    public async Task DrRecoverabilityList_AnswersAPageOfRows_InIdOrder_EachWithItsDataSource_AndHonoursItsFilters()
    {
        var results = demo.Services.GetRequiredService<IStageResultsService>();
        var all = (await results.ListRecoverabilityAsync(ct: Ct)).Items.OrderBy(row => row.Id, StringComparer.Ordinal).ToList();
        Assert.NotEmpty(all);

        var page = await CallAsync(RecoverabilityTool, new() { ["limit"] = 100 });

        Assert.Equal(all.Select(row => row.Id), page.GetProperty("items").EnumerateArray().Select(Id));
        Assert.Equal(all.Count, page.GetProperty("total").GetInt32());
        Assert.All(page.GetProperty("items").EnumerateArray(), row => Assert.Equal("demo", row.GetProperty("dataSource").GetString()));
        var state = all[0].State;
        var byState = await CallAsync(RecoverabilityTool, new() { ["state"] = state.ToUpperInvariant(), ["limit"] = 100 });
        Assert.Equal(all.Where(row => row.State == state).Select(row => row.Id), byState.GetProperty("items").EnumerateArray().Select(Id));
        var customer = all.First(row => row.CustomerId is not null).CustomerId!;
        var byCustomer = await CallAsync(RecoverabilityTool, new() { ["customerId"] = customer, ["limit"] = 100 });
        Assert.Equal(all.Where(row => row.CustomerId == customer).Select(row => row.Id), byCustomer.GetProperty("items").EnumerateArray().Select(Id));
    }

    [Fact]
    public async Task DrRecoverabilityList_NothingMatches_SaysSo_AndABadFilterOrPageIsRefused()
    {
        var none = await CallAsync(RecoverabilityTool, new() { ["customerId"] = "cust-nobody" });

        Assert.Equal(0, none.GetProperty("items").GetArrayLength());
        Assert.Equal(StageResultsMessages.NoRowsMatch, none.GetProperty("message").GetString());
        Assert.StartsWith("VALIDATION: Unknown state 'maybe'", await CallFailingAsync(RecoverabilityTool, new() { ["state"] = "maybe" }), StringComparison.Ordinal);
        Assert.StartsWith("VALIDATION: customerId must be 1 to 128 characters", await CallFailingAsync(RecoverabilityTool, new() { ["customerId"] = "bad id" }), StringComparison.Ordinal);
        Assert.Equal("VALIDATION: limit must be between 1 and 100.", await CallFailingAsync(RecoverabilityTool, new() { ["limit"] = 101 }));
    }

    // ---- dr_run_evidence

    [Fact]
    public async Task DrRunEvidence_ADrillWithStageResults_ReturnsTheRunAndItsModulesAsAPage_WithNoEvidencePointer()
    {
        var sample = new DemoStageSamples().Drills(DateTimeOffset.UtcNow).First(drill => drill.Modules.Length >= 2);
        var operationId = sample.Drill.ValidationId;
        var expected = (await demo.Services.GetRequiredService<IStageResultsService>().GetRunEvidenceAsync(operationId, Ct))!;
        var ordered = expected.Modules.OrderBy(module => StageNames.OrderOf(module.Stage)).ThenBy(module => module.Id, StringComparer.Ordinal).ToList();

        var reply = await CallAsync(EvidenceTool, new() { ["operationId"] = operationId, ["limit"] = 1 });

        Assert.Equal(operationId, reply.GetProperty("operationId").GetString());
        Assert.Equal(expected.CellId, reply.GetProperty("cellId").GetString());
        Assert.Equal(expected.OverallResult, reply.GetProperty("overallResult").GetString());
        Assert.Equal("demo", reply.GetProperty("dataSource").GetString());
        Assert.Equal(StageResultsMessages.EvidencePointer, reply.GetProperty("message").GetString());
        Assert.False(reply.TryGetProperty("evidenceBundle", out var bundle) && bundle.ValueKind != JsonValueKind.Null, "no evidence index is published, so there is no pointer");
        var modules = reply.GetProperty("modules");
        Assert.Equal(ordered.Count, modules.GetProperty("total").GetInt32());
        Assert.Equal(1, modules.GetProperty("limit").GetInt32());
        Assert.Equal([(ordered[0].Stage, ordered[0].Id)], modules.GetProperty("items").EnumerateArray().Select(module => (module.GetProperty("stage").GetString()!, module.GetProperty("id").GetString()!)));
        Assert.True(modules.GetProperty("hasMore").GetBoolean());
        var walked = new List<(string, string)> { (ordered[0].Stage, ordered[0].Id) };
        var cursor = modules.GetProperty("nextCursor").GetString();
        while (cursor is not null)
        {
            var next = (await CallAsync(EvidenceTool, new() { ["operationId"] = operationId, ["limit"] = 1, ["cursor"] = cursor })).GetProperty("modules");
            walked.AddRange(next.GetProperty("items").EnumerateArray().Select(module => (module.GetProperty("stage").GetString()!, module.GetProperty("id").GetString()!)));
            cursor = next.TryGetProperty("nextCursor", out var following) ? following.GetString() : null;
        }

        Assert.Equal(ordered.Select(module => (module.Stage, module.Id)), walked);
    }

    [Fact]
    public async Task DrRunEvidence_ASucceededDrillTheSourceHoldsNoStageResultsFor_AnswersWithAnEmptyPageAndAMessage_NeverAnError()
    {
        var sampleIds = new DemoStageSamples().Drills(DateTimeOffset.UtcNow).Select(drill => drill.Drill.ValidationId).ToHashSet(StringComparer.Ordinal);
        var operation = SeededOperations.First(candidate => candidate.Status == OperationStatus.Succeeded && !sampleIds.Contains(candidate.Id));

        var reply = await CallAsync(EvidenceTool, new() { ["operationId"] = operation.Id });

        Assert.Equal(operation.Id, reply.GetProperty("operationId").GetString());
        Assert.Equal(operation.CellId, reply.GetProperty("cellId").GetString());
        Assert.False(reply.TryGetProperty("overallResult", out _));
        Assert.Equal(0, reply.GetProperty("modules").GetProperty("items").GetArrayLength());
        Assert.Equal(DrRunEvidenceView.NoStageResultsMessage, reply.GetProperty("modules").GetProperty("message").GetString());
        Assert.Equal(StageResultsMessages.EvidencePointer, reply.GetProperty("message").GetString());
        Assert.Equal("demo", reply.GetProperty("dataSource").GetString());
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).Select(tool => tool.Name).ToHashSet(StringComparer.Ordinal);
        Assert.All(ToolNamePattern().Matches(DrRunEvidenceView.NoStageResultsMessage).Select(match => match.Value), name => Assert.Contains(name, tools));
    }

    [Fact]
    public async Task DrRunEvidence_AnUnknownOperationIsNotFound_ADrillThatHasNotSucceededIsABusinessRule_AndABadIdIsValidation()
    {
        var notSucceeded = SeededOperations.First(operation => operation.Status != OperationStatus.Succeeded);

        Assert.Equal("NOT_FOUND: Operation 'op-nowhere' not found.", await CallFailingAsync(EvidenceTool, new() { ["operationId"] = "op-nowhere" }));
        var refused = await CallFailingAsync(EvidenceTool, new() { ["operationId"] = notSucceeded.Id });
        Assert.StartsWith($"BUSINESS_RULE: Operation '{notSucceeded.Id}' has no run evidence", refused, StringComparison.Ordinal);
        Assert.Contains(notSucceeded.Status.ToString(), refused, StringComparison.Ordinal);
        Assert.StartsWith("VALIDATION: operationId must be 1 to 128 characters", await CallFailingAsync(EvidenceTool, new() { ["operationId"] = "bad id" }), StringComparison.Ordinal);
        Assert.Equal("VALIDATION: limit must be between 1 and 100.", await CallFailingAsync(EvidenceTool, new() { ["operationId"] = notSucceeded.Id, ["limit"] = 0 }));
    }

    [Fact]
    public async Task TheDescriptionOfDrRunEvidence_SaysWhyThereIsNoEvidencePointer_InTheWordsOfThePointerText()
    {
        var tool = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).Single(candidate => candidate.Name == EvidenceTool);

        Assert.Contains("no evidence index is published yet", tool.Description, StringComparison.Ordinal);
        Assert.Contains(StageResultsMessages.EvidencePointer, tool.Description, StringComparison.Ordinal);
    }

    // ---- what a list tool does before and after it reads

    [Fact]
    public async Task EveryListTool_RefusesABadLimitOrCursor_BeforeItReadsAnyService()
    {
        var catalog = new Mock<IStageModuleCatalogService>(MockBehavior.Strict);
        var scenarios = new Mock<IScenarioService>(MockBehavior.Strict);
        var results = new Mock<IStageResultsService>(MockBehavior.Strict);
        var drills = new Mock<IDrValidationService>(MockBehavior.Strict);

        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => StageTools.ListStageModules(catalog.Object, limit: 0, ct: Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => StageTools.ListStageModules(catalog.Object, cursor: "not-a-cursor", ct: Ct));
        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => StageTools.ResolveStageProfile(scenarios.Object, ScanCellTypes.Forensic, "protect", limit: 101, ct: Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => StageTools.ResolveStageProfile(scenarios.Object, ScanCellTypes.Forensic, "protect", cursor: "not-a-cursor", ct: Ct));
        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => DrTools.ListDrRecoverability(results.Object, limit: -1, ct: Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => DrTools.ListDrRecoverability(results.Object, cursor: "not-a-cursor", ct: Ct));
        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => DrTools.GetDrRunEvidence(drills.Object, results.Object, "op-1", limit: 0, ct: Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => DrTools.GetDrRunEvidence(drills.Object, results.Object, "op-1", cursor: "not-a-cursor", ct: Ct));

        catalog.VerifyNoOtherCalls();
        scenarios.VerifyNoOtherCalls();
        results.VerifyNoOtherCalls();
        drills.VerifyNoOtherCalls();
    }

    [Fact]
    public async Task EveryListTool_PutsItsListInTheOrderItDocuments_WhateverOrderTheServiceAnswersIn()
    {
        var details = StageFixtures.Service().Modules;
        var shuffled = details.Select(detail => (StageModuleSummary)detail with { }).Reverse().ToList();
        var catalog = new Mock<IStageModuleCatalogService>(MockBehavior.Strict);
        catalog.Setup(service => service.ListAsync(null, null, null, null, It.IsAny<CancellationToken>())).ReturnsAsync(shuffled);
        var rows = StageFixtures.Service().Modules.Where(module => module.Stage == "protect")
            .Select(module => new StageProfileRow { Id = module.Id, Stage = module.Stage, Enabled = false, Mode = ScanModes.Advisory, Required = false, Options = new Dictionary<string, JsonElement>(), Source = StageProfileSources.Default, Class = module.Class, Recommended = false, Weight = 1 })
            .Reverse().ToList();
        var scenarios = new Mock<IScenarioService>(MockBehavior.Strict);
        scenarios.Setup(service => service.ResolveStageProfileAsync(ScanCellTypes.Forensic, "protect", null, It.IsAny<CancellationToken>())).ReturnsAsync(rows);
        var recoverability = ProtectedRows().Reverse().ToList();
        var results = new Mock<IStageResultsService>(MockBehavior.Strict);
        results.Setup(service => service.ListRecoverabilityAsync(null, null, It.IsAny<CancellationToken>())).ReturnsAsync(new StageResultsPage<RecoverabilityRow>(recoverability, false, null, ScanResultsSources.Demo));

        var modules = await StageTools.ListStageModules(catalog.Object, limit: 100, ct: Ct);
        var profile = await StageTools.ResolveStageProfile(scenarios.Object, ScanCellTypes.Forensic, "protect", limit: 100, ct: Ct);
        var rowsPage = await DrTools.ListDrRecoverability(results.Object, limit: 100, ct: Ct);

        Assert.Equal(details.Select(detail => detail.Id).Order(StringComparer.Ordinal), modules.Items.Select(item => item.Id));
        Assert.Equal(rows.Select(row => row.Id).Order(StringComparer.Ordinal), profile.Items.Select(item => item.Id));
        Assert.Equal(recoverability.Select(row => row.Id).Order(StringComparer.Ordinal), rowsPage.Items.Select(item => item.Id));
    }

    private static readonly string[] CellIds = ["cell-c", "cell-a", "cell-b"];

    private static IEnumerable<RecoverabilityRow> ProtectedRows() =>
        CellIds.Select(id => new RecoverabilityRow { Id = id, Kind = RecoverabilityKinds.Cell, Name = id, State = RecoverabilityStates.Proven, DataSource = ScanResultsSources.Demo });

    [Fact]
    public async Task ARecoverabilityPageThatTheReaderCutShort_SaysSo_AndAnEmptyPageCarriesTheMessageOfTheSource()
    {
        var results = new Mock<IStageResultsService>(MockBehavior.Strict);
        results.Setup(service => service.ListRecoverabilityAsync(null, null, It.IsAny<CancellationToken>())).ReturnsAsync(new StageResultsPage<RecoverabilityRow>([.. ProtectedRows()], true, null, ScanResultsSources.Workspace));
        results.Setup(service => service.ListRecoverabilityAsync("cust-1", null, It.IsAny<CancellationToken>())).ReturnsAsync(new StageResultsPage<RecoverabilityRow>([], false, StageResultsMessages.Unconfigured, ScanResultsSources.Unconfigured));

        var cut = await DrTools.ListDrRecoverability(results.Object, ct: Ct);
        var empty = await DrTools.ListDrRecoverability(results.Object, "cust-1", ct: Ct);

        Assert.Contains("stopped at its row limit", cut.Message, StringComparison.Ordinal);
        Assert.Equal(3, cut.Total);
        Assert.Equal(StageResultsMessages.Unconfigured, empty.Message);
    }

    [Fact]
    public async Task AWorkspaceOutage_ReachesTheCallerAsTheUnavailableRefusalItIs_NeverAnEmptyAnswer()
    {
        var outage = new DependencyUnavailableException("The workspace cannot be read.");
        var results = new Mock<IStageResultsService>(MockBehavior.Strict);
        results.Setup(service => service.ListRecoverabilityAsync(It.IsAny<string?>(), It.IsAny<string?>(), It.IsAny<CancellationToken>())).ThrowsAsync(outage);
        results.Setup(service => service.GetProtectionPostureAsync(It.IsAny<string>(), It.IsAny<CancellationToken>())).ThrowsAsync(outage);
        results.Setup(service => service.GetRunEvidenceAsync(It.IsAny<string>(), It.IsAny<CancellationToken>())).ThrowsAsync(outage);
        var drills = new Mock<IDrValidationService>(MockBehavior.Strict);
        drills.Setup(service => service.GetStatusAsync("op-1", It.IsAny<CancellationToken>())).ReturnsAsync(new Operation { Id = "op-1", CellId = "cell-1", CustomerId = "cust-1", OperationType = "dr-validation", Status = OperationStatus.Succeeded });

        var failures = new[]
        {
            await Assert.ThrowsAsync<DependencyUnavailableException>(() => DrTools.ListDrRecoverability(results.Object, ct: Ct)),
            await Assert.ThrowsAsync<DependencyUnavailableException>(() => ProtectionTools.GetProtectionPosture(results.Object, "cell-1", Ct)),
            await Assert.ThrowsAsync<DependencyUnavailableException>(() => DrTools.GetDrRunEvidence(drills.Object, results.Object, "op-1", ct: Ct)),
        };

        Assert.All(failures, failure => Assert.Equal(ServiceErrorKind.Unavailable, ServiceErrors.KindOf(failure)));
    }

    // ---- helpers

    private static JsonElement Json(string text)
    {
        using var document = JsonDocument.Parse(text);
        return document.RootElement.Clone();
    }

    private static string Id(JsonElement item) => item.GetProperty("id").GetString()!;

    // What the MCP endpoint sends for a value: the options the SDK serializes a tool's answer with.
    private static JsonNode? ToNode<T>(T value) => JsonSerializer.SerializeToNode(value, McpJsonUtilities.DefaultOptions);

    private async Task<JsonElement> CallAsync(string tool, Dictionary<string, object?> arguments) => (await CallRawAsync(tool, arguments)).Json;

    private async Task<(JsonElement Json, string Raw)> CallRawAsync(string tool, Dictionary<string, object?> arguments)
    {
        var response = await demo.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);

        Assert.True(response.IsError != true, $"{tool} failed: {Text(response)}");
        var raw = Text(response);
        using var document = JsonDocument.Parse(raw);
        return (document.RootElement.Clone(), raw);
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

    [GeneratedRegex(@"\b[a-z]+(?:_[a-z]+)+\b", RegexOptions.CultureInvariant)]
    private static partial Regex ToolNamePattern();
}
