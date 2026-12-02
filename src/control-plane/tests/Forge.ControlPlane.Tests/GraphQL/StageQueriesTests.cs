using System.Security.Claims;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Forge.ControlPlane.GraphQL;
using Forge.ControlPlane.GraphQL.Queries;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Services;
using HotChocolate;
using HotChocolate.Execution;
using HotChocolate.Types.Pagination;
using Microsoft.Extensions.DependencyInjection;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.GraphQL;

/// <summary>
/// The seven stage fields of the GraphQL schema: <c>stageModules</c>, <c>stageModule</c>, <c>stageProfile</c>, <c>protectionPosture</c>,
/// <c>drRunEvidence</c>, <c>drRecoverability</c> and <c>scenarios</c>. They only read, they are described, they refuse an anonymous caller (the refusal is
/// tested with a one-resolver executor, because the development host is permissive), the four lists and <c>drRunEvidence.modules</c> are connections under the
/// schema's paging options, and the nested lists of <c>stageModule</c> and <c>protectionPosture</c> stop at the caps the MCP tools use. The data is read from the
/// services at run time, so a descriptor or a seed that changes does not need an edit here.
/// </summary>
public sealed partial class StageQueriesTests(ScanQueriesTests.GraphQlHost host) : IClassFixture<ScanQueriesTests.GraphQlHost>
{
    private static readonly string[] Fields = ["stageModules", "stageModule", "stageProfile", "protectionPosture", "drRunEvidence", "drRecoverability", "scenarios"];

    private static readonly string[] ConnectionFields = ["stageModules", "stageProfile", "drRecoverability", "scenarios"];

    private static readonly HashSet<string> MiddlewareArguments = ["first", "after", "last", "before", "where", "order"];

    private static readonly IReadOnlyList<Operation> SeededOperations = DemoScenarios.All(DateTimeOffset.UtcNow).First(scenario => scenario.Id == "default").Operations;

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    public static TheoryData<string> FieldNames => [.. Fields];

    public static TheoryData<string> ConnectionFieldNames => [.. ConnectionFields];

    private IStageModuleCatalogService Catalog => host.Services.GetRequiredService<IStageModuleCatalogService>();

    private static string ArgumentsOf(string field) => field switch
    {
        "stageProfile" => "(cellType: \"validation-twin\", stage: \"scan\", first: 1)",
        "stageModules" or "drRecoverability" or "scenarios" => "(first: 1)",
        _ => string.Empty,
    };

    // ---- the schema

    [Fact]
    public async Task TheSevenFields_AreOnTheQueryType_EachDescribed_AndNoneResolvesAScenario()
    {
        var schema = Data(await PostAsync("""{ __schema { queryType { fields { name description args { name description } } } } }"""), "__schema");

        var fields = schema.GetProperty("queryType").GetProperty("fields").EnumerateArray().ToDictionary(field => field.GetProperty("name").GetString()!, StringComparer.Ordinal);
        Assert.All(Fields, name => Assert.True(fields.ContainsKey(name), $"{name} is not a field of the query type"));
        foreach (var name in Fields)
        {
            Assert.False(string.IsNullOrWhiteSpace(fields[name].GetProperty("description").GetString()), $"{name} has no description");
            Assert.DoesNotMatch(PlanningId(), fields[name].GetProperty("description").GetString()!);
            foreach (var argument in fields[name].GetProperty("args").EnumerateArray().Where(argument => !MiddlewareArguments.Contains(argument.GetProperty("name").GetString()!)))
            {
                Assert.False(string.IsNullOrWhiteSpace(argument.GetProperty("description").GetString()), $"{name}({argument.GetProperty("name").GetString()}) has no description");
                Assert.DoesNotMatch(PlanningId(), argument.GetProperty("description").GetString()!);
            }
        }

        Assert.DoesNotContain(fields.Keys, name => name.Contains("scenarioResolve", StringComparison.OrdinalIgnoreCase) || name.Contains("resolveScenario", StringComparison.OrdinalIgnoreCase) || name.Contains("scenarioPlan", StringComparison.OrdinalIgnoreCase));
        Assert.Equal(["cellType", "manifestId", "stage"], fields["stageProfile"].GetProperty("args").EnumerateArray().Select(argument => argument.GetProperty("name").GetString()!).Where(name => !MiddlewareArguments.Contains(name)).Order(StringComparer.Ordinal));
        Assert.Equal(["maturity", "stage", "status", "tier"], fields["stageModules"].GetProperty("args").EnumerateArray().Select(argument => argument.GetProperty("name").GetString()!).Where(name => !MiddlewareArguments.Contains(name)).Order(StringComparer.Ordinal));
        Assert.Equal(["customerId", "state"], fields["drRecoverability"].GetProperty("args").EnumerateArray().Select(argument => argument.GetProperty("name").GetString()!).Where(name => !MiddlewareArguments.Contains(name)).Order(StringComparer.Ordinal));
    }

    [Theory]
    [MemberData(nameof(ConnectionFieldNames))]
    public async Task EveryList_IsAConnection_WithRelayArgumentsATotalCountAndPageInfo(string field)
    {
        var schema = Data(await PostAsync("""{ __schema { queryType { fields { name args { name } type { name kind ofType { name kind } } } } } }"""), "__schema");

        var declared = schema.GetProperty("queryType").GetProperty("fields").EnumerateArray().Single(candidate => candidate.GetProperty("name").GetString() == field);
        var arguments = declared.GetProperty("args").EnumerateArray().Select(argument => argument.GetProperty("name").GetString()).ToList();
        Assert.Contains("first", arguments);
        Assert.Contains("after", arguments);
        var type = declared.GetProperty("type").GetProperty("name").GetString() ?? declared.GetProperty("type").GetProperty("ofType").GetProperty("name").GetString();
        Assert.EndsWith("Connection", type, StringComparison.Ordinal);
        var answer = Data(await PostAsync($"{{ {field}{ArgumentsOf(field)} {{ totalCount pageInfo {{ hasNextPage endCursor }} nodes {{ id }} }} }}"), field);
        Assert.True(answer.GetProperty("totalCount").GetInt32() >= 2, $"{field} should hold at least two items to page over");
        Assert.True(answer.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean());
        Assert.Single(answer.GetProperty("nodes").EnumerateArray());
    }

    [Theory]
    [MemberData(nameof(ConnectionFieldNames))]
    public async Task EveryList_RefusesAPageLargerThanTheSchemasMaximum(string field)
    {
        var arguments = ArgumentsOf(field).Replace("first: 1", $"first: {PagingDefaults.MaxPageSize + 1}", StringComparison.Ordinal);
        if (!arguments.Contains("first:", StringComparison.Ordinal))
        {
            arguments = $"(first: {PagingDefaults.MaxPageSize + 1})";
        }

        var response = await PostAsync($"{{ {field}{arguments} {{ nodes {{ id }} }} }}");

        Assert.True(response.TryGetProperty("errors", out var errors), response.ToString());
        Assert.Contains("maximum allowed items per page", errors[0].GetProperty("message").GetString(), StringComparison.Ordinal);
    }

    // ---- stageModules, stageModule

    [Fact]
    public async Task StageModules_ReturnsThePagedCatalog_InIdOrder_AndAFilterKeepsWhatTheCatalogKeeps()
    {
        var expected = (await Catalog.ListAsync(ct: Ct)).Select(module => module.Id).Order(StringComparer.Ordinal).ToList();

        var walked = new List<string>();
        string? cursor = null;
        do
        {
            var after = cursor is null ? string.Empty : $", after: \"{cursor}\"";
            var page = Data(await PostAsync($"{{ stageModules(first: 25{after}) {{ totalCount pageInfo {{ hasNextPage endCursor }} nodes {{ id }} }} }}"), "stageModules");
            Assert.Equal(expected.Count, page.GetProperty("totalCount").GetInt32());
            walked.AddRange(page.GetProperty("nodes").EnumerateArray().Select(Id));
            cursor = page.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean() ? page.GetProperty("pageInfo").GetProperty("endCursor").GetString() : null;
        }
        while (cursor is not null);

        Assert.Equal(expected, walked);
        var filtered = Data(await PostAsync("""{ stageModules(first: 50, stage: "PROTECT", maturity: "ga") { nodes { id stage maturity } } }"""), "stageModules");
        var expectedFiltered = (await Catalog.ListAsync(stage: "protect", maturity: "ga", ct: Ct)).Select(module => module.Id).Order(StringComparer.Ordinal).Take(50);
        Assert.Equal(expectedFiltered, filtered.GetProperty("nodes").EnumerateArray().Select(Id));
        Assert.All(filtered.GetProperty("nodes").EnumerateArray(), node => Assert.Equal(("protect", "ga"), (node.GetProperty("stage").GetString(), node.GetProperty("maturity").GetString())));
        var refused = SingleError(await PostAsync("""{ stageModules(first: 1, stage: "nowhere") { nodes { id } } }"""));
        Assert.Equal("VALIDATION", Code(refused));
    }

    [Fact]
    public async Task StageModule_ReturnsTheDetail_WithTheNestedListsCutAtTheirCaps_AndTheMembersThatSayWhatWasCut()
    {
        var module = Catalog.Modules.First(candidate => candidate.Prerequisites.Count > 0 && candidate.IdentityRoles.Count > 0);
        var expected = StageModuleView.From(module);

        var answer = Data(await PostAsync($$"""{ stageModule(id: "{{module.Id}}") { id stage maturity tier native verdictSource weight billing { model unit notes } options { defaults schema omitted } prerequisites { id kind } prerequisitesOmitted egress egressOmitted identityRoles { kind name } identityRolesOmitted docs docsOmitted licence { spdx class invocation } } }"""), "stageModule");

        Assert.Equal((module.Id, module.Stage, module.Maturity, module.Tier, module.Native), (Id(answer), answer.GetProperty("stage").GetString(), answer.GetProperty("maturity").GetString(), answer.GetProperty("tier").GetString(), answer.GetProperty("native").GetBoolean()));
        Assert.Equal(expected.Prerequisites.Select(prerequisite => prerequisite.Id), answer.GetProperty("prerequisites").EnumerateArray().Select(Id));
        Assert.Equal((expected.PrerequisitesOmitted, expected.EgressOmitted, expected.IdentityRolesOmitted, expected.DocsOmitted, expected.Options.Omitted), (answer.GetProperty("prerequisitesOmitted").GetInt32(), answer.GetProperty("egressOmitted").GetInt32(), answer.GetProperty("identityRolesOmitted").GetInt32(), answer.GetProperty("docsOmitted").GetInt32(), answer.GetProperty("options").GetProperty("omitted").GetInt32()));
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(answer.GetProperty("options").GetProperty("schema").GetRawText()), JsonNode.Parse(expected.Options.Schema.GetRawText())));
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(answer.GetProperty("options").GetProperty("defaults").GetRawText()), JsonNode.Parse(expected.Options.Defaults.GetRawText())));
    }

    [Fact]
    public async Task StageModule_AnUnknownId_IsNotFound_AndAnIdThatIsNoIdentifierIsAValidationError()
    {
        var missing = SingleError(await PostAsync("""{ stageModule(id: "no-such-module") { id } }"""));
        var invalid = SingleError(await PostAsync("""{ stageModule(id: "bad id") { id } }"""));

        Assert.Equal(("NOT_FOUND", "Stage module 'no-such-module' not found."), (Code(missing), Message(missing)));
        Assert.Equal(("VALIDATION", "id must be 1 to 128 characters: letters, digits and . _ : -, starting with a letter or digit."), (Code(invalid), Message(invalid)));
    }

    // ---- stageProfile

    [Fact]
    public async Task StageProfile_ReturnsTheRowsOfTheStage_AsTheResolverGivesThem_AndAStoredManifestIsLaidOverThem()
    {
        var resolver = host.Services.GetRequiredService<StageProfileResolver>();
        var expected = resolver.Resolve(ScanCellTypes.ValidationTwin, ScoreStages.Protect).OrderBy(row => row.Id, StringComparer.Ordinal).ToList();
        var flipped = expected.First(row => !row.Enabled);
        var manifest = await host.Services.GetRequiredService<IManifestService>().CreateAsync(
            "cust-contoso",
            $"Stage fields {Guid.NewGuid():N}",
            "recovery:\n  mode: basic\n  regions: [primary]\n" + $"spec:\n  modules:\n    {flipped.Id}:\n      enabled: true\n      mode: advisory\n",
            Ct);

        var defaults = Data(await PostAsync("""{ stageProfile(cellType: "VALIDATION-TWIN", stage: "protect", first: 50) { totalCount nodes { id stage enabled mode required source reason class recommended weight options { key value } } } }"""), "stageProfile");
        var laid = Data(await PostAsync($$"""{ stageProfile(cellType: "validation-twin", stage: "protect", manifestId: "{{manifest.Id}}", first: 50) { nodes { id enabled source } } }"""), "stageProfile");

        Assert.Equal(expected.Count, defaults.GetProperty("totalCount").GetInt32());
        Assert.Equal(expected.Select(row => row.Id).Take(50), defaults.GetProperty("nodes").EnumerateArray().Select(Id));
        var node = defaults.GetProperty("nodes").EnumerateArray().First();
        Assert.Equal((expected[0].Enabled, expected[0].Mode, expected[0].Source, expected[0].Class), (node.GetProperty("enabled").GetBoolean(), node.GetProperty("mode").GetString(), node.GetProperty("source").GetString(), node.GetProperty("class").GetString()));
        var changed = laid.GetProperty("nodes").EnumerateArray().Single(row => Id(row) == flipped.Id);
        Assert.Equal((true, StageProfileSources.Manifest), (changed.GetProperty("enabled").GetBoolean(), changed.GetProperty("source").GetString()));
    }

    [Fact]
    public async Task StageProfile_AnOptionWhoseValueIsJsonNull_IsANullValue_NotAnErrorForTheWholeField()
    {
        var doubles = new Doubles();
        doubles.Scenarios.Setup(service => service.ResolveStageProfileAsync("forensic", "protect", null, It.IsAny<CancellationToken>())).ReturnsAsync(
        [
            new StageProfileRow
            {
                Id = "row-a",
                Stage = ScoreStages.Protect,
                Enabled = false,
                Mode = ScanModes.Advisory,
                Required = false,
                Options = new Dictionary<string, JsonElement> { ["timeoutMinutes"] = JsonSerializer.SerializeToElement(15), ["retention"] = JsonSerializer.SerializeToElement<string?>(null) },
                Source = StageProfileSources.Default,
                Class = "check",
                Recommended = false,
                Weight = 1,
            },
        ]);
        var executor = await doubles.BuildExecutorAsync();

        var response = await ExecuteAsync(executor, """{ stageProfile(cellType: "forensic", stage: "protect", first: 5) { nodes { id options { key value } } } }""", Reader());

        var options = Data(response, "stageProfile").GetProperty("nodes")[0].GetProperty("options").EnumerateArray().ToList();
        Assert.Equal(["retention", "timeoutMinutes"], options.Select(option => option.GetProperty("key").GetString()));
        Assert.Equal(JsonValueKind.Null, options[0].GetProperty("value").ValueKind);
        Assert.Equal(15, options[1].GetProperty("value").GetInt32());
    }

    [Fact]
    public async Task StageProfile_BadArgumentsAreValidationErrors_AndAnUnknownManifestIsNotFound()
    {
        var cell = SingleError(await PostAsync("""{ stageProfile(cellType: "mainframe", stage: "protect", first: 1) { nodes { id } } }"""));
        var stage = SingleError(await PostAsync("""{ stageProfile(cellType: "forensic", stage: "nowhere", first: 1) { nodes { id } } }"""));
        var manifest = SingleError(await PostAsync("""{ stageProfile(cellType: "forensic", stage: "protect", manifestId: "mfst-none", first: 1) { nodes { id } } }"""));

        Assert.Equal("VALIDATION", Code(cell));
        Assert.Equal("VALIDATION", Code(stage));
        Assert.Equal(("NOT_FOUND", "Manifest 'mfst-none' not found."), (Code(manifest), Message(manifest)));
    }

    // ---- protectionPosture

    [Fact]
    public async Task ProtectionPosture_AnswersWithTheSamplePostureOfTheDemo_WithItsCaps_AndSaysWhereItComesFrom()
    {
        var results = host.Services.GetRequiredService<IStageResultsService>();
        var cell = SeededOperations.Select(operation => operation.CellId).Distinct(StringComparer.Ordinal).First(candidate => results.GetProtectionPostureAsync(candidate, Ct).GetAwaiter().GetResult().Posture is not null);

        var answer = Data(await PostAsync($$"""{ protectionPosture(cellId: "{{cell}}") { dataSource message posture { cellId vaults { id } vaultsOmitted items { total protected neverDrilled } findings { id } findingsOmitted gate { decision reasons } } } }"""), "protectionPosture");

        Assert.Equal("demo", answer.GetProperty("dataSource").GetString());
        Assert.Equal(cell, answer.GetProperty("posture").GetProperty("cellId").GetString());
        Assert.True(answer.GetProperty("posture").GetProperty("vaults").GetArrayLength() <= StageViewLimits.Vaults);
        Assert.True(answer.GetProperty("posture").GetProperty("findings").GetArrayLength() <= StageViewLimits.Findings);
        Assert.Equal(JsonValueKind.Null, answer.GetProperty("message").ValueKind);
        var invalid = SingleError(await PostAsync("""{ protectionPosture(cellId: "bad id") { dataSource } }"""));
        Assert.Equal(("VALIDATION", "cellId must be 1 to 128 characters: letters, digits and . _ : -, starting with a letter or digit."), (Code(invalid), Message(invalid)));
    }

    [Fact]
    public async Task ProtectionPosture_CutsTheVaultsAndTheFindingsAtTheirCaps()
    {
        var doubles = new Doubles();
        doubles.Results.Setup(service => service.GetProtectionPostureAsync("cell-1", It.IsAny<CancellationToken>())).ReturnsAsync(new ProtectionPostureResult(
            new ProtectionPostureView
            {
                CellId = "cell-1",
                Items = new PostureItemsView(40, 30, 5, null),
                Vaults = [.. Enumerable.Range(0, 30).Select(index => new PostureVaultView { Id = $"vault-{index:D2}", Type = "recovery-services-vault" })],
                Findings = [.. Enumerable.Range(0, 30).Select(index => new PostureFindingView($"finding-{index:D2}", ScanFindingSeverities.Low, "backup", "A finding."))],
            },
            null,
            ScanResultsSources.Workspace));
        var executor = await doubles.BuildExecutorAsync();

        var response = await ExecuteAsync(executor, """{ protectionPosture(cellId: "cell-1") { dataSource posture { vaults { id } vaultsOmitted findings { id } findingsOmitted } } }""", Reader());

        var posture = Data(response, "protectionPosture").GetProperty("posture");
        Assert.Equal((StageViewLimits.Vaults, 5, StageViewLimits.Findings, 5), (posture.GetProperty("vaults").GetArrayLength(), posture.GetProperty("vaultsOmitted").GetInt32(), posture.GetProperty("findings").GetArrayLength(), posture.GetProperty("findingsOmitted").GetInt32()));
        Assert.Equal(ScanResultsSources.Workspace, Data(response, "protectionPosture").GetProperty("dataSource").GetString());
    }

    // ---- drRunEvidence

    [Fact]
    public async Task DrRunEvidence_ReturnsTheRun_WithItsModulesAsAConnection_AndNoEvidencePointer()
    {
        var sample = new DemoStageSamples().Drills(DateTimeOffset.UtcNow).First(drill => drill.Modules.Length >= 2);
        var operationId = sample.Drill.ValidationId;
        var expected = (await host.Services.GetRequiredService<IStageResultsService>().GetRunEvidenceAsync(operationId, Ct))!;
        var ordered = expected.Modules.OrderBy(module => StageNames.OrderOf(module.Stage)).ThenBy(module => module.Id, StringComparer.Ordinal).Select(module => (module.Stage, module.Id)).ToList();

        var first = Data(await PostAsync($$"""{ drRunEvidence(operationId: "{{operationId}}") { operationId cellId overallResult dataSource evidenceBundle message modules(first: 1) { totalCount pageInfo { hasNextPage endCursor } nodes { stage id mode state } } } }"""), "drRunEvidence");

        Assert.Equal((operationId, expected.CellId, expected.OverallResult, "demo"), (first.GetProperty("operationId").GetString(), first.GetProperty("cellId").GetString(), first.GetProperty("overallResult").GetString(), first.GetProperty("dataSource").GetString()));
        Assert.Equal(JsonValueKind.Null, first.GetProperty("evidenceBundle").ValueKind);
        Assert.Equal(StageResultsMessages.EvidencePointer, first.GetProperty("message").GetString());
        var modules = first.GetProperty("modules");
        Assert.Equal(ordered.Count, modules.GetProperty("totalCount").GetInt32());
        Assert.Equal([ordered[0]], modules.GetProperty("nodes").EnumerateArray().Select(node => (node.GetProperty("stage").GetString()!, Id(node))));
        var walked = modules.GetProperty("nodes").EnumerateArray().Select(node => (node.GetProperty("stage").GetString()!, Id(node))).ToList();
        var cursor = modules.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean() ? modules.GetProperty("pageInfo").GetProperty("endCursor").GetString() : null;
        while (cursor is not null)
        {
            var page = Data(await PostAsync($$"""{ drRunEvidence(operationId: "{{operationId}}") { modules(first: 1, after: "{{cursor}}") { pageInfo { hasNextPage endCursor } nodes { stage id } } } }"""), "drRunEvidence").GetProperty("modules");
            walked.AddRange(page.GetProperty("nodes").EnumerateArray().Select(node => (node.GetProperty("stage").GetString()!, Id(node))));
            cursor = page.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean() ? page.GetProperty("pageInfo").GetProperty("endCursor").GetString() : null;
        }

        Assert.Equal(ordered, walked);
    }

    [Fact]
    public async Task DrRunEvidence_ASucceededDrillTheSourceHoldsNoStageResultsFor_HasAnEmptyConnection_NeverAnError()
    {
        var sampleIds = new DemoStageSamples().Drills(DateTimeOffset.UtcNow).Select(drill => drill.Drill.ValidationId).ToHashSet(StringComparer.Ordinal);
        var operation = SeededOperations.First(candidate => candidate.Status == OperationStatus.Succeeded && !sampleIds.Contains(candidate.Id));

        var answer = Data(await PostAsync($$"""{ drRunEvidence(operationId: "{{operation.Id}}") { operationId cellId overallResult message modulesMessage dataSource modules { totalCount nodes { id } } } }"""), "drRunEvidence");

        Assert.Equal((operation.Id, operation.CellId), (answer.GetProperty("operationId").GetString(), answer.GetProperty("cellId").GetString()));
        Assert.Equal(JsonValueKind.Null, answer.GetProperty("overallResult").ValueKind);
        Assert.Equal(0, answer.GetProperty("modules").GetProperty("totalCount").GetInt32());
        Assert.Equal(DrRunEvidenceView.NoStageResultsMessage, answer.GetProperty("modulesMessage").GetString());
        Assert.Equal(StageResultsMessages.EvidencePointer, answer.GetProperty("message").GetString());
    }

    [Fact]
    public async Task DrRunEvidence_AnUnknownOperationIsNotFound_ADrillThatHasNotSucceededIsABusinessRule_AndABadIdIsValidation()
    {
        var notSucceeded = SeededOperations.First(operation => operation.Status != OperationStatus.Succeeded);

        var missing = SingleError(await PostAsync("""{ drRunEvidence(operationId: "op-nowhere") { operationId } }"""));
        var refused = SingleError(await PostAsync($$"""{ drRunEvidence(operationId: "{{notSucceeded.Id}}") { operationId } }"""));
        var invalid = SingleError(await PostAsync("""{ drRunEvidence(operationId: "bad id") { operationId } }"""));

        Assert.Equal(("NOT_FOUND", "Operation 'op-nowhere' not found."), (Code(missing), Message(missing)));
        Assert.Equal("BUSINESS_RULE", Code(refused));
        Assert.StartsWith($"Operation '{notSucceeded.Id}' has no run evidence", Message(refused), StringComparison.Ordinal);
        Assert.Equal("VALIDATION", Code(invalid));
    }

    [Fact]
    public async Task TheDrRunEvidenceField_IsDescribedAsHavingNoEvidencePointer_InTheWordsOfThePointerText_AndItsModulesAreAConnection()
    {
        var schema = Data(await PostAsync("""{ __schema { queryType { fields { name description } } } }"""), "__schema");
        var type = Data(await PostAsync("""{ __type(name: "DrRunEvidenceView") { fields { name args { name } type { name kind ofType { name kind } } } } }"""), "__type");

        var field = schema.GetProperty("queryType").GetProperty("fields").EnumerateArray().Single(candidate => candidate.GetProperty("name").GetString() == "drRunEvidence");
        Assert.Contains(StageResultsMessages.EvidencePointer, Words(field.GetProperty("description").GetString()), StringComparison.Ordinal);
        var modules = type.GetProperty("fields").EnumerateArray().Single(candidate => candidate.GetProperty("name").GetString() == "modules");
        Assert.Contains(modules.GetProperty("args").EnumerateArray(), argument => argument.GetProperty("name").GetString() == "first");
        var typeName = modules.GetProperty("type").GetProperty("name").GetString() ?? modules.GetProperty("type").GetProperty("ofType").GetProperty("name").GetString();
        Assert.EndsWith("Connection", typeName, StringComparison.Ordinal);
    }

    // ---- drRecoverability, scenarios

    [Fact]
    public async Task DrRecoverability_ReturnsTheRows_InIdOrder_WithTheirDataSource_AndHonoursItsFilters()
    {
        var results = host.Services.GetRequiredService<IStageResultsService>();
        var all = (await results.ListRecoverabilityAsync(ct: Ct)).Items.OrderBy(row => row.Id, StringComparer.Ordinal).ToList();
        var state = all[0].State;

        var page = Data(await PostAsync("{ drRecoverability(first: 50) { totalCount nodes { id kind state dataSource } } }"), "drRecoverability");
        var byState = Data(await PostAsync($$"""{ drRecoverability(first: 50, state: "{{state.ToUpperInvariant()}}") { nodes { id } } }"""), "drRecoverability");

        Assert.Equal(all.Count, page.GetProperty("totalCount").GetInt32());
        Assert.Equal(all.Select(row => row.Id).Take(50), page.GetProperty("nodes").EnumerateArray().Select(Id));
        Assert.All(page.GetProperty("nodes").EnumerateArray(), node => Assert.Equal("demo", node.GetProperty("dataSource").GetString()));
        Assert.Equal(all.Where(row => row.State == state).Select(row => row.Id).Take(50), byState.GetProperty("nodes").EnumerateArray().Select(Id));
        Assert.Equal("VALIDATION", Code(SingleError(await PostAsync("""{ drRecoverability(first: 1, state: "maybe") { nodes { id } } }"""))));
        Assert.Equal("VALIDATION", Code(SingleError(await PostAsync("""{ drRecoverability(first: 1, customerId: "bad id") { nodes { id } } }"""))));
    }

    [Fact]
    public async Task Scenarios_ReturnsTheTemplates_InIdOrder_EachWithWhatTheServiceSays()
    {
        var expected = (await host.Services.GetRequiredService<IScenarioService>().ListAsync(Ct)).OrderBy(scenario => scenario.Id, StringComparer.Ordinal).ToList();

        var page = Data(await PostAsync("{ scenarios(first: 50) { totalCount nodes { id title purpose appliesTo stages moduleCount } } }"), "scenarios");

        Assert.Equal(expected.Count, page.GetProperty("totalCount").GetInt32());
        var nodes = page.GetProperty("nodes").EnumerateArray().ToList();
        Assert.Equal(expected.Select(scenario => scenario.Id), nodes.Select(Id));
        for (var index = 0; index < nodes.Count; index++)
        {
            Assert.Equal((expected[index].Title, expected[index].Purpose, expected[index].ModuleCount), (nodes[index].GetProperty("title").GetString(), nodes[index].GetProperty("purpose").GetString(), nodes[index].GetProperty("moduleCount").GetInt32()));
            Assert.Equal(expected[index].AppliesTo, nodes[index].GetProperty("appliesTo").EnumerateArray().Select(item => item.GetString()));
        }
    }

    // ---- who may ask: the development host signs everyone in, so a one-resolver executor is the only coverage of production behaviour

    [Theory]
    [MemberData(nameof(FieldNames))]
    public async Task EveryStageField_RefusesAnAnonymousCaller_BeforeAnyServiceIsRead(string field)
    {
        var doubles = new Doubles();
        var executor = await doubles.BuildExecutorAsync();

        var response = await ExecuteAsync(executor, Doubles.QueryOf(field), new ClaimsPrincipal(new ClaimsIdentity()));
        var raw = response.GetRawText();

        Assert.True(response.TryGetProperty("errors", out var errors), raw);
        Assert.True(errors.GetArrayLength() == 1, raw);
        Assert.True(errors[0].TryGetProperty("extensions", out var extensions) && extensions.TryGetProperty("code", out var code) && code.GetString() == "AUTH_NOT_AUTHENTICATED", raw);
        var leaked = response.TryGetProperty("data", out var data) && data.ValueKind == JsonValueKind.Object && data.TryGetProperty(field, out var value) && value.ValueKind != JsonValueKind.Null;
        Assert.False(leaked, raw);
        doubles.AssertNothingWasRead();
    }

    [Theory]
    [MemberData(nameof(FieldNames))]
    public async Task EveryStageField_ResolvesForAForgeReadRole(string field)
    {
        var doubles = new Doubles();
        var executor = await doubles.BuildExecutorAsync();

        var response = await ExecuteAsync(executor, Doubles.QueryOf(field), Reader());

        Assert.False(response.TryGetProperty("errors", out _), response.GetRawText());
        Assert.NotEqual(JsonValueKind.Null, response.GetProperty("data").GetProperty(field).ValueKind);
    }

    [Theory]
    [MemberData(nameof(FieldNames))]
    public async Task EveryStageField_RefusesAnAuthenticatedCallerWithoutAForgeRole(string field)
    {
        var doubles = new Doubles();
        var executor = await doubles.BuildExecutorAsync();
        var user = new ClaimsPrincipal(new ClaimsIdentity([new Claim(ClaimTypes.Name, "caller")], authenticationType: "Test"));

        var response = await ExecuteAsync(executor, Doubles.QueryOf(field), user);
        var error = Assert.Single(response.GetProperty("errors").EnumerateArray());

        Assert.Equal("AUTH_NOT_AUTHORIZED", error.GetProperty("extensions").GetProperty("code").GetString());
        doubles.AssertNothingWasRead();
    }

    [Fact]
    public async Task NoStageFieldChangesAnything_TheSchemaHasNoMutationForThem_AndTheServicesHoldTheSameAfterEveryField()
    {
        var before = await SnapshotAsync();

        foreach (var field in Fields.Where(name => name != "drRunEvidence" && name != "protectionPosture" && name != "stageModule"))
        {
            Data(await PostAsync($"{{ {field}{ArgumentsOf(field)} {{ nodes {{ id }} }} }}"), field);
        }

        Assert.Equal(before, await SnapshotAsync());
        var mutations = Data(await PostAsync("""{ __schema { mutationType { fields { name } } } }"""), "__schema").GetProperty("mutationType").GetProperty("fields").EnumerateArray().Select(field => field.GetProperty("name").GetString()!).ToList();
        Assert.DoesNotContain(mutations, name => Fields.Any(field => name.Contains(field, StringComparison.OrdinalIgnoreCase)) || name.Contains("scenario", StringComparison.OrdinalIgnoreCase));
    }

    // ---- helpers

    private static ClaimsPrincipal Reader() => new(new ClaimsIdentity(
        [new Claim(ClaimTypes.Name, "operator"), new Claim(ClaimTypes.Role, ForgeRoles.Operator)],
        authenticationType: "Test"));

    private async Task<string> SnapshotAsync() => JsonSerializer.Serialize(new
    {
        scenarios = await host.Services.GetRequiredService<IScenarioService>().ListAsync(Ct),
        modules = Catalog.Modules.Select(module => module.Id),
        operations = await host.Services.GetRequiredService<IDrValidationService>().ListAllAsync(ct: Ct),
    });

    private static async Task<JsonElement> ExecuteAsync(IRequestExecutor executor, string query, ClaimsPrincipal user)
    {
        var request = OperationRequestBuilder.New().SetDocument(query).SetUser(user).Build();
        var result = await executor.ExecuteAsync(request);
        using var document = JsonDocument.Parse(result.ToJson());
        return document.RootElement.Clone();
    }

    /// <summary>The four services the stage fields read, as doubles that answer from the fixture catalog and hold a record of every call.</summary>
    private sealed class Doubles
    {
        private static readonly StageModuleCatalogService Real = StageFixtures.Service();

        public Doubles()
        {
            var id = Real.Modules[0].Id;
            Catalog.Setup(service => service.ListAsync(null, null, null, null, It.IsAny<CancellationToken>())).Returns(() => Real.ListAsync());
            Catalog.Setup(service => service.GetAsync(id, It.IsAny<CancellationToken>())).Returns(() => Real.GetAsync(id));
            Scenarios.Setup(service => service.ListAsync(It.IsAny<CancellationToken>())).ReturnsAsync([new ScenarioSummary { Id = "scn-1", Title = "A scenario", Purpose = "A purpose.", AppliesTo = [ScanCellTypes.Forensic], Stages = [], ModuleCount = 0 }]);
            Scenarios.Setup(service => service.ResolveStageProfileAsync("forensic", "scan", null, It.IsAny<CancellationToken>())).ReturnsAsync([StageRow("row-a"), StageRow("row-b")]);
            Results.SetupGet(service => service.Source).Returns(ScanResultsSources.Demo);
            Results.Setup(service => service.GetProtectionPostureAsync("cell-1", It.IsAny<CancellationToken>())).ReturnsAsync(new ProtectionPostureResult(null, StageResultsMessages.NoSamplePosture, ScanResultsSources.Demo));
            Results.Setup(service => service.ListRecoverabilityAsync(null, null, It.IsAny<CancellationToken>())).ReturnsAsync(
                new StageResultsPage<RecoverabilityRow>([new RecoverabilityRow { Id = "cell-1", Kind = RecoverabilityKinds.Cell, Name = "cell-1", State = RecoverabilityStates.Proven, DataSource = ScanResultsSources.Demo }], false, null, ScanResultsSources.Demo));
            Results.Setup(service => service.GetRunEvidenceAsync("op-1", It.IsAny<CancellationToken>())).ReturnsAsync(new RunEvidence
            {
                OperationId = "op-1",
                CellId = "cell-1",
                OverallResult = ScanOverallResults.Pass,
                Modules = [],
                DataSource = ScanResultsSources.Demo,
            });
            DrService.Setup(service => service.GetStatusAsync("op-1", It.IsAny<CancellationToken>())).ReturnsAsync(new Operation { Id = "op-1", CellId = "cell-1", CustomerId = "cust-1", OperationType = "dr-validation", Status = OperationStatus.Succeeded });
        }

        public Mock<IStageModuleCatalogService> Catalog { get; } = new();

        public Mock<IScenarioService> Scenarios { get; } = new();

        public Mock<IStageResultsService> Results { get; } = new();

        public Mock<IDrValidationService> DrService { get; } = new();

        public static string QueryOf(string field) => field switch
        {
            "stageModules" => "{ stageModules(first: 1) { nodes { id } } }",
            "stageModule" => $$"""{ stageModule(id: "{{Real.Modules[0].Id}}") { id } }""",
            "stageProfile" => """{ stageProfile(cellType: "forensic", stage: "scan", first: 1) { nodes { id } } }""",
            "protectionPosture" => """{ protectionPosture(cellId: "cell-1") { dataSource } }""",
            "drRunEvidence" => """{ drRunEvidence(operationId: "op-1") { operationId modules { totalCount } } }""",
            "drRecoverability" => "{ drRecoverability(first: 1) { nodes { id } } }",
            _ => "{ scenarios(first: 1) { nodes { id } } }",
        };

        // HotChocolate cancels a request after 30 seconds unless told otherwise, and the first request of a new executor can take longer on
        // a machine that is running the whole suite; a request that was cancelled answers HC0045 and says nothing about authorization.
        public async Task<IRequestExecutor> BuildExecutorAsync() =>
            await new ServiceCollection()
                .AddLogging()
                .AddAuthorizationCore(options => options.AddPolicy(
                    ForgeAuthentication.ReadPolicy,
                    policy => policy
                        .RequireAuthenticatedUser()
                        .RequireRole(ForgeRoles.ReadAccess.Split(','))))
                .AddSingleton(Catalog.Object)
                .AddSingleton(Scenarios.Object)
                .AddSingleton(Results.Object)
                .AddSingleton(DrService.Object)
                .AddGraphQLServer()
                .AddQueryType<Query>()
                .AddTypeExtension<StageQueries>()
                .AddTypeExtension<DrRunEvidenceViewExtension>()
                .AddTypeExtension<StageProfileRowExtension>()
                .AddAuthorization()
                .AddFiltering()
                .AddSorting()
                .AddJsonTypeConverter()
                .ModifyRequestOptions(options => options.ExecutionTimeout = TimeSpan.FromMinutes(10))
                .BuildRequestExecutorAsync();

        public void AssertNothingWasRead()
        {
            var calls = Catalog.Invocations.Concat(Scenarios.Invocations).Concat(Results.Invocations).Concat(DrService.Invocations).Select(call => call.ToString()).ToList();
            Assert.True(calls.Count == 0, "a service was read: " + string.Join("; ", calls));
        }

        private static StageProfileRow StageRow(string id) => new()
        {
            Id = id,
            Stage = ScoreStages.Scan,
            Enabled = false,
            Mode = ScanModes.Advisory,
            Required = false,
            Options = new Dictionary<string, JsonElement>(),
            Source = StageProfileSources.Default,
            Class = "check",
            Recommended = false,
            Weight = 1,
        };
    }

    private static string Id(JsonElement item) => item.GetProperty("id").GetString()!;

    private static JsonElement Data(JsonElement response, string field)
    {
        Assert.False(response.TryGetProperty("errors", out var errors), errors.ToString());
        return response.GetProperty("data").GetProperty(field);
    }

    private static JsonElement SingleError(JsonElement response)
    {
        Assert.True(response.TryGetProperty("errors", out var errors), response.ToString());
        return Assert.Single(errors.EnumerateArray());
    }

    private static string? Code(JsonElement error) => error.GetProperty("extensions").GetProperty("code").GetString();

    private static string? Message(JsonElement error) => error.GetProperty("message").GetString();

    // A description as one line: the comments of a field wrap, and the schema keeps the line breaks.
    private static string Words(string? text) => string.Join(' ', (text ?? string.Empty).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    private async Task<JsonElement> PostAsync(string graphql)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query = graphql }), Encoding.UTF8, "application/json");
        using var response = await host.Client.PostAsync("/graphql", content, Ct);
        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        return document.RootElement.Clone();
    }

    // A decision, concern, clarification, contract or criterion id of a plan: none may reach a description a caller reads.
    [GeneratedRegex(@"\b(?:D|DC|C|CL|AC|SPEC)-\d+\b", RegexOptions.CultureInvariant)]
    private static partial Regex PlanningId();
}
