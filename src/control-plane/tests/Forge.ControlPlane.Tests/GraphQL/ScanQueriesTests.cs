using System.Security.Claims;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Forge.ControlPlane.GraphQL;
using Forge.ControlPlane.GraphQL.Queries;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Forge.ControlPlane.Tests.Services;
using HotChocolate;
using HotChocolate.Execution;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.DependencyInjection;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.GraphQL;

/// <summary>
/// The four scan fields of the GraphQL schema: <c>scanModules</c>,
/// <c>scanModule(id)</c>, <c>scanProfile(cellType, manifestId)</c> and <c>drScanCoverage(operationId)</c>. They only read, they are
/// described, they refuse an anonymous caller (the refusal is tested with a one-resolver executor, because the development host is
/// permissive), and each deliberate refusal of the services keeps its message and its code. The data is read from the services at
/// run time, so a descriptor or a seed that changes does not need an edit here.
/// </summary>
public sealed class ScanQueriesTests(ScanQueriesTests.GraphQlHost host) : IClassFixture<ScanQueriesTests.GraphQlHost>
{
    private const string Recovery = "recovery:\n  mode: basic\n  regions: [primary]\n";

    private static readonly IReadOnlyList<Operation> SeededOperations = DemoScenarios.All(DateTimeOffset.UtcNow).First(scenario => scenario.Id == "default").Operations;

    public static TheoryData<string> CellTypes => [.. ScanCellTypes.All];

    public static TheoryData<string> DrillsWithCoverage => [.. SeededOperations.Where(operation => operation.ScanCoverage is not null).Select(operation => operation.Id)];

    public static TheoryData<string, string> DrillsThatHaveNotSucceeded
    {
        get
        {
            var data = new TheoryData<string, string>();
            foreach (var operation in SeededOperations.Where(operation => operation.Status != OperationStatus.Succeeded))
            {
                data.Add(operation.Id, operation.Status.ToString());
            }

            return data;
        }
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private IScanCatalogService Catalog => host.Services.GetRequiredService<IScanCatalogService>();

    // ---- scanModules

    [Fact]
    public async Task ScanModules_ReturnsThePagedCatalog_WithATotalCount_InTheServicesOrder()
    {
        var expected = (await Catalog.ListAsync(ct: Ct)).Select(module => module.Id).ToList();
        Assert.True(expected.Count >= 3, "the catalog should hold at least three modules to page over");

        var first = Data(await PostAsync("{ scanModules(first: 2) { totalCount pageInfo { hasNextPage endCursor } nodes { id } } }"), "scanModules");

        Assert.Equal(expected.Count, first.GetProperty("totalCount").GetInt32());
        Assert.True(first.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean());
        Assert.Equal(expected.Take(2), first.GetProperty("nodes").EnumerateArray().Select(Id));

        // Walking from the end cursor reaches every module once, in the same order.
        var walked = first.GetProperty("nodes").EnumerateArray().Select(Id).ToList();
        var cursor = first.GetProperty("pageInfo").GetProperty("endCursor").GetString();
        while (cursor is not null)
        {
            var page = Data(await PostAsync($$"""{ scanModules(first: 2, after: "{{cursor}}") { pageInfo { hasNextPage endCursor } nodes { id } } }"""), "scanModules");
            walked.AddRange(page.GetProperty("nodes").EnumerateArray().Select(Id));
            cursor = page.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean() ? page.GetProperty("pageInfo").GetProperty("endCursor").GetString() : null;
        }

        Assert.Equal(expected, walked);
    }

    [Fact]
    public async Task ScanModules_EachNodeCarriesTheSummary_WithTheDefaultsOfEveryCellType()
    {
        var module = (await Catalog.ListAsync(ct: Ct))[0];

        var page = Data(await PostAsync("{ scanModules(first: 1) { nodes { id displayName priority group status class appliesTo billingModel prerequisiteKinds defaults { key value { enabled mode required } } } } }"), "scanModules");

        var node = page.GetProperty("nodes")[0];
        Assert.Equal(module.Id, Id(node));
        Assert.Equal((module.DisplayName, module.Priority, module.Group, module.Status, module.Class, module.BillingModel), (node.GetProperty("displayName").GetString(), node.GetProperty("priority").GetString(), node.GetProperty("group").GetString(), node.GetProperty("status").GetString(), node.GetProperty("class").GetString(), node.GetProperty("billingModel").GetString()));
        Assert.Equal(module.AppliesTo, node.GetProperty("appliesTo").EnumerateArray().Select(item => item.GetString()));
        Assert.Equal(module.PrerequisiteKinds, node.GetProperty("prerequisiteKinds").EnumerateArray().Select(item => item.GetString()));
        var defaults = node.GetProperty("defaults").EnumerateArray().ToDictionary(pair => pair.GetProperty("key").GetString()!, pair => pair.GetProperty("value"), StringComparer.Ordinal);
        Assert.Equal(ScanCellTypes.All.Order(StringComparer.Ordinal), defaults.Keys.Order(StringComparer.Ordinal));
        Assert.All(ScanCellTypes.All, cellType =>
        {
            var expected = module.Defaults[cellType];
            Assert.Equal((expected.Enabled, expected.Mode, expected.Required), (defaults[cellType].GetProperty("enabled").GetBoolean(), defaults[cellType].GetProperty("mode").GetString(), defaults[cellType].GetProperty("required").GetBoolean()));
        });
    }

    // ---- scanModule

    [Fact]
    public async Task ScanModule_ReturnsTheDetail_OptionsSchemaPrerequisitesEgressRolesAndDocs()
    {
        var module = Catalog.Modules.First(candidate => candidate.Prerequisites.Count > 0 && candidate.IdentityRoles.Count > 0);

        var answer = Data(await PostAsync($$"""{ scanModule(id: "{{module.Id}}") { id verdictSource weight billing { model unit notes } options { defaults schema } prerequisites { id kind description values } egress identityRoles { kind name scope actions reason } docs } }"""), "scanModule");

        Assert.Equal(module.Id, Id(answer));
        Assert.Equal((module.VerdictSource, module.Weight), (answer.GetProperty("verdictSource").GetString(), answer.GetProperty("weight").GetDouble()));
        Assert.Equal((module.Billing.Model, module.Billing.Unit, module.Billing.Notes), (answer.GetProperty("billing").GetProperty("model").GetString(), answer.GetProperty("billing").GetProperty("unit").GetString(), answer.GetProperty("billing").GetProperty("notes").GetString()));
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(answer.GetProperty("options").GetProperty("schema").GetRawText()), JsonNode.Parse(module.Options.Schema.GetRawText())), "the options schema differs from the descriptor's");
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(answer.GetProperty("options").GetProperty("defaults").GetRawText()), JsonNode.Parse(module.Options.Defaults.GetRawText())), "the option defaults differ from the descriptor's");
        Assert.Equal(module.Prerequisites.Select(prerequisite => (prerequisite.Id, prerequisite.Kind, prerequisite.Description)), answer.GetProperty("prerequisites").EnumerateArray().Select(prerequisite => (Id(prerequisite), prerequisite.GetProperty("kind").GetString()!, prerequisite.GetProperty("description").GetString()!)));
        Assert.Equal(module.Egress, answer.GetProperty("egress").EnumerateArray().Select(item => item.GetString()));
        Assert.Equal(module.IdentityRoles.Select(role => (role.Kind, role.Name, role.Scope, role.Reason)), answer.GetProperty("identityRoles").EnumerateArray().Select(role => (role.GetProperty("kind").GetString()!, role.GetProperty("name").GetString()!, role.GetProperty("scope").GetString()!, role.GetProperty("reason").GetString()!)));
        Assert.Equal(module.Docs, answer.GetProperty("docs").EnumerateArray().Select(item => item.GetString()));
    }

    [Fact]
    public async Task ScanModule_AnUnknownId_IsNotFound_AndABlankOneIsAValidationError()
    {
        var missing = SingleError(await PostAsync("""{ scanModule(id: "no-such-module") { id } }"""));
        var blank = SingleError(await PostAsync("""{ scanModule(id: "  ") { id } }"""));

        Assert.Equal(("NOT_FOUND", "Scan module 'no-such-module' not found."), (Code(missing), Message(missing)));
        Assert.Equal("VALIDATION", Code(blank));
    }

    [Fact]
    public async Task ScanModule_AnUnknownId_IsMadeSafeBeforeItIsEchoed()
    {
        var hostile = new string('q', 100);

        var error = SingleError(await PostAsync($$"""{ scanModule(id: "{{hostile}}") { id } }"""));

        Assert.Equal(("NOT_FOUND", $"Scan module '{new string('q', 64)}...' not found."), (Code(error), Message(error)));
    }

    // ---- scanProfile

    [Theory]
    [MemberData(nameof(CellTypes))]
    public async Task ScanProfile_WithoutAManifest_ReturnsTheDefaults_ForEveryCellType(string cellType)
    {
        var defaults = Catalog.GetDefaults(cellType);
        var catalogIds = Catalog.Modules.Select(module => module.Id).Order(StringComparer.Ordinal).ToList();

        var answer = Data(await PostAsync($$"""{ scanProfile(cellType: "{{cellType}}") { cellType source passThroughKeys warnings entries { id enabled mode required source willRun skipReason options { key value } } } }"""), "scanProfile");

        Assert.Equal((cellType, ScanProfileSources.Defaults), (answer.GetProperty("cellType").GetString(), answer.GetProperty("source").GetString()));
        Assert.Empty(answer.GetProperty("passThroughKeys").EnumerateArray());
        Assert.Empty(answer.GetProperty("warnings").EnumerateArray());
        var entries = answer.GetProperty("entries").EnumerateArray().ToList();
        Assert.Equal(catalogIds, entries.Select(Id));
        foreach (var entry in entries)
        {
            var expected = defaults[Id(entry)];
            Assert.Equal((expected.Enabled, expected.Mode, expected.Required, ScanEntrySources.Default), (entry.GetProperty("enabled").GetBoolean(), entry.GetProperty("mode").GetString(), entry.GetProperty("required").GetBoolean(), entry.GetProperty("source").GetString()));
            // Whether it will run is read from the descriptor file (switched on, and a script named there), not from a service.
            var enabled = ScanSourceCatalog.DefaultEnabled(Id(entry), cellType);
            Assert.Equal(ScanSourceCatalog.WillRun(Id(entry), enabled), entry.GetProperty("willRun").GetBoolean());
            Assert.Equal(ScanSourceCatalog.SkipReason(Id(entry), enabled), entry.GetProperty("skipReason").GetString());
        }
    }

    [Fact]
    public async Task ScanProfile_WithAManifest_LaysItsScanEntriesOverTheDefaults_ThroughTheDeployedWiring()
    {
        var module = Catalog.Modules.First(candidate => ScanCellTypes.All.Any(cellType => Catalog.GetDefaults(cellType)[candidate.Id].Enabled));
        var cellType = ScanCellTypes.All.First(candidate => Catalog.GetDefaults(candidate)[module.Id].Enabled);
        var manifest = await CreateManifestAsync(Recovery + $"spec:\n  modules:\n    {module.Id}:\n      enabled: false\n    {module.Id}x:\n      enabled: true\n");

        var answer = Data(await PostAsync($$"""{ scanProfile(cellType: "{{cellType}}", manifestId: "{{manifest.Id}}") { source passThroughKeys warnings entries { id enabled willRun skipReason source } } }"""), "scanProfile");

        Assert.Equal(ScanProfileSources.Overrides, answer.GetProperty("source").GetString());
        Assert.Equal([$"{module.Id}x"], answer.GetProperty("passThroughKeys").EnumerateArray().Select(key => key.GetString()));
        Assert.Equal([$"Module key '{module.Id}x' is not a scan module and passes through unchanged; did you mean '{module.Id}'?"], answer.GetProperty("warnings").EnumerateArray().Select(warning => warning.GetString()));
        var changed = answer.GetProperty("entries").EnumerateArray().Single(entry => Id(entry) == module.Id);
        Assert.Equal((false, false, ScanSkipReasons.Disabled, ScanEntrySources.Override), (changed.GetProperty("enabled").GetBoolean(), changed.GetProperty("willRun").GetBoolean(), changed.GetProperty("skipReason").GetString(), changed.GetProperty("source").GetString()));
        Assert.All(answer.GetProperty("entries").EnumerateArray().Where(entry => Id(entry) != module.Id), entry => Assert.Equal(ScanEntrySources.Default, entry.GetProperty("source").GetString()));
    }

    [Fact]
    public async Task ScanProfile_AManifestThatSwitchesAModuleOn_SaysWhatItsDescriptorSays_ForEveryCellType()
    {
        // A module that is off by default in every CELL type (read from the descriptors), so that switching it on is a change the profile must show.
        var id = ScanSourceCatalog.Ids.First(candidate => ScanCellTypes.All.All(cellType => !ScanSourceCatalog.DefaultEnabled(candidate, cellType)));
        var manifest = await CreateManifestAsync(Recovery + $"spec:\n  modules:\n    {id}:\n      enabled: true\n");

        foreach (var cellType in ScanCellTypes.All)
        {
            var answer = Data(await PostAsync($$"""{ scanProfile(cellType: "{{cellType}}", manifestId: "{{manifest.Id}}") { entries { id enabled willRun skipReason source } } }"""), "scanProfile");

            var changed = answer.GetProperty("entries").EnumerateArray().Single(entry => Id(entry) == id);
            Assert.Equal(
                (true, ScanEntrySources.Override, ScanSourceCatalog.WillRun(id, enabled: true), ScanSourceCatalog.SkipReason(id, enabled: true)),
                (changed.GetProperty("enabled").GetBoolean(), changed.GetProperty("source").GetString(), changed.GetProperty("willRun").GetBoolean(), changed.GetProperty("skipReason").GetString()));
        }
    }

    [Fact]
    public async Task ScanProfile_ABlankManifestId_MeansNoManifest()
    {
        var without = Data(await PostAsync("""{ scanProfile(cellType: "forensic") { source entries { id enabled } } }"""), "scanProfile");

        var blank = Data(await PostAsync("""{ scanProfile(cellType: "forensic", manifestId: "  ") { source entries { id enabled } } }"""), "scanProfile");

        Assert.Equal(without.GetRawText(), blank.GetRawText());
    }

    [Fact]
    public async Task ScanProfile_AnUnknownCellType_IsRefused_AnUnknownManifestIsNotFound_AndABrokenManifestIsRefusedWithTheRulesMessages()
    {
        var advisory = Catalog.Modules.First(module => module.Defaults.Values.Any(cell => cell.Mode == ScanModes.Advisory));
        var broken = await CreateManifestAsync(Recovery + $"spec:\n  modules:\n    {advisory.Id}:\n      enabled: true\n      mode: advisory\n      required: true\n");

        var cellType = SingleError(await PostAsync("""{ scanProfile(cellType: "mars") { source } }"""));
        var manifest = SingleError(await PostAsync("""{ scanProfile(cellType: "forensic", manifestId: "mfst-nobody") { source } }"""));
        var rules = SingleError(await PostAsync($$"""{ scanProfile(cellType: "validation-twin", manifestId: "{{broken.Id}}") { source } }"""));

        Assert.Equal(("VALIDATION", $"Unknown CELL type 'mars'. Valid values: {ScanCellTypes.Names}."), (Code(cellType), Message(cellType)));
        Assert.Equal(("NOT_FOUND", "Manifest 'mfst-nobody' not found."), (Code(manifest), Message(manifest)));
        Assert.Equal(("VALIDATION", $"Module '{advisory.Id}': required:true needs mode 'gate'"), (Code(rules), Message(rules)));
    }

    // ---- drScanCoverage

    [Theory]
    [MemberData(nameof(DrillsWithCoverage))]
    public async Task DrScanCoverage_OfADrillThatCarriesIt_ReturnsTheVerdictAndOneRowForEachModuleThatRan(string operationId)
    {
        var stored = (await host.Services.GetRequiredService<IDrValidationService>().GetScanCoverageAsync(operationId, Ct))!;

        var answer = Data(await PostAsync($$"""{ drScanCoverage(operationId: "{{operationId}}") { operationId cellType overall securityHealth recommendedNotRun modules { id mode required state fraction reason findingCounts { critical high medium low info } } } }"""), "drScanCoverage");

        Assert.Equal((stored.OperationId, stored.CellType, stored.Overall, stored.SecurityHealth), (answer.GetProperty("operationId").GetString(), answer.GetProperty("cellType").GetString(), answer.GetProperty("overall").GetString(), answer.GetProperty("securityHealth").GetDouble()));
        Assert.Equal(stored.RecommendedNotRun, answer.GetProperty("recommendedNotRun").EnumerateArray().Select(item => item.GetString()));
        Assert.Equal(
            stored.Modules.Select(row => (row.Id, row.Mode, row.Required, row.State, row.Fraction, row.Reason, row.FindingCounts)),
            answer.GetProperty("modules").EnumerateArray().Select(row => (Id(row), row.GetProperty("mode").GetString()!, row.GetProperty("required").GetBoolean(), row.GetProperty("state").GetString()!, row.GetProperty("fraction").GetDouble(), row.GetProperty("reason").GetString(), new ScanFindingCounts(row.GetProperty("findingCounts").GetProperty("critical").GetInt32(), row.GetProperty("findingCounts").GetProperty("high").GetInt32(), row.GetProperty("findingCounts").GetProperty("medium").GetInt32(), row.GetProperty("findingCounts").GetProperty("low").GetInt32(), row.GetProperty("findingCounts").GetProperty("info").GetInt32()))));
    }

    [Fact]
    public async Task DrScanCoverage_OfADrillWithoutCoverage_IsNullAndNoError()
    {
        var without = SeededOperations.First(operation => operation.Status == OperationStatus.Succeeded && operation.ScanCoverage is null);

        var response = await PostAsync($$"""{ drScanCoverage(operationId: "{{without.Id}}") { overall } }""");

        Assert.False(response.TryGetProperty("errors", out _), response.ToString());
        Assert.Equal(JsonValueKind.Null, response.GetProperty("data").GetProperty("drScanCoverage").ValueKind);
    }

    [Fact]
    public async Task DrScanCoverage_AnUnknownOperation_IsNotFound_AndABlankOneIsAValidationError()
    {
        var missing = SingleError(await PostAsync("""{ drScanCoverage(operationId: "op-nobody") { overall } }"""));
        var blank = SingleError(await PostAsync("""{ drScanCoverage(operationId: " ") { overall } }"""));

        Assert.Equal(("NOT_FOUND", "Operation 'op-nobody' not found."), (Code(missing), Message(missing)));
        Assert.Equal(("VALIDATION", "operationId is required."), (Code(blank), Message(blank)));
    }

    [Theory]
    [MemberData(nameof(DrillsThatHaveNotSucceeded))]
    public async Task DrScanCoverage_BeforeTheOperationHasSucceeded_IsABusinessRuleRefusal(string operationId, string status)
    {
        var error = SingleError(await PostAsync($$"""{ drScanCoverage(operationId: "{{operationId}}") { overall } }"""));

        Assert.Equal(("BUSINESS_RULE", $"Operation '{operationId}' has no scan coverage: coverage exists once the operation has succeeded, and its status is {status}."), (Code(error), Message(error)));
    }

    // ---- the one recorded change to an existing field

    [Fact]
    public async Task DrHistory_ReturnsTheSeededScanCoverage_AndItsFilterAndSortTypesStillBuild()
    {
        var withCoverage = SeededOperations.Where(operation => operation.ScanCoverage is not null).ToList();
        var cell = withCoverage[0].CellId;

        var all = Data(await PostAsync($$"""{ drHistory(cellId: "{{cell}}", limit: 100) { nodes { id scanCoverage { overall } } } }"""), "drHistory");
        var filtered = Data(await PostAsync($$"""{ drHistory(cellId: "{{cell}}", limit: 100, where: { scanCoverage: { overall: { eq: "{{withCoverage[0].ScanCoverage!.Overall}}" } } }) { nodes { id scanCoverage { overall } } } }"""), "drHistory");
        var sorted = Data(await PostAsync($$"""{ drHistory(cellId: "{{cell}}", limit: 100, order: { scanCoverage: { overall: ASC } }) { nodes { id } } }"""), "drHistory");

        var nodes = all.GetProperty("nodes").EnumerateArray().ToList();
        Assert.All(nodes, node => Assert.Equal(withCoverage.FirstOrDefault(operation => operation.Id == Id(node))?.ScanCoverage?.Overall, node.GetProperty("scanCoverage").ValueKind == JsonValueKind.Null ? null : node.GetProperty("scanCoverage").GetProperty("overall").GetString()));
        Assert.Contains(nodes, node => node.GetProperty("scanCoverage").ValueKind != JsonValueKind.Null);
        Assert.Equal(
            withCoverage.Where(operation => operation.CellId == cell && operation.ScanCoverage!.Overall == withCoverage[0].ScanCoverage!.Overall).Select(operation => operation.Id).Order(StringComparer.Ordinal),
            filtered.GetProperty("nodes").EnumerateArray().Select(Id).Order(StringComparer.Ordinal));
        Assert.Equal(nodes.Count, sorted.GetProperty("nodes").GetArrayLength());
    }

    // ---- what the schema says about the fields

    [Fact]
    public async Task TheFourFields_AreDescribed_WithTheArgumentsTheContractNames_AndNoScanFieldWrites()
    {
        var schema = Data(await PostAsync("""{ __schema { queryType { fields { name description args { name description } } } mutationType { fields { name } } subscriptionType { fields { name } } } }"""), "__schema");

        var query = schema.GetProperty("queryType").GetProperty("fields").EnumerateArray().ToDictionary(field => field.GetProperty("name").GetString()!, StringComparer.Ordinal);
        var arguments = new Dictionary<string, string[]>(StringComparer.Ordinal)
        {
            ["scanModules"] = ["after", "before", "first", "last"],
            ["scanModule"] = ["id"],
            ["scanProfile"] = ["cellType", "manifestId"],
            ["drScanCoverage"] = ["operationId"],
        };
        foreach (var (name, expected) in arguments)
        {
            Assert.True(query.TryGetValue(name, out var field), $"the query field {name} is missing");
            Assert.False(string.IsNullOrWhiteSpace(field.GetProperty("description").GetString()), $"{name} has no description");
            Assert.Equal(expected, field.GetProperty("args").EnumerateArray().Select(argument => argument.GetProperty("name").GetString()!).Order(StringComparer.Ordinal));
            Assert.All(field.GetProperty("args").EnumerateArray().Where(argument => !new[] { "first", "after", "last", "before" }.Contains(argument.GetProperty("name").GetString())), argument => Assert.False(string.IsNullOrWhiteSpace(argument.GetProperty("description").GetString()), $"{name}({argument.GetProperty("name").GetString()}) has no description"));
        }

        var writers = schema.GetProperty("mutationType").GetProperty("fields").EnumerateArray().Concat(schema.GetProperty("subscriptionType").GetProperty("fields").EnumerateArray())
            .Select(field => field.GetProperty("name").GetString()!)
            .Where(name => name.Contains("scan", StringComparison.OrdinalIgnoreCase));
        Assert.Empty(writers);
    }

    [Fact]
    public async Task ScanProfile_IsDescribedWithTheRuleOfWillRun_AndSoAreItsWillRunAndSkipReasonFields()
    {
        var schema = Data(await PostAsync("""{ __schema { queryType { fields { name description } } } }"""), "__schema");
        var entry = Data(await PostAsync("""{ __type(name: "ScanProfileEntry") { fields { name description } } }"""), "__type");

        var field = schema.GetProperty("queryType").GetProperty("fields").EnumerateArray().Single(candidate => candidate.GetProperty("name").GetString() == "scanProfile");
        var members = entry.GetProperty("fields").EnumerateArray().ToDictionary(member => member.GetProperty("name").GetString()!, member => Words(member.GetProperty("description").GetString()), StringComparer.Ordinal);

        var described = Words(field.GetProperty("description").GetString());
        Assert.Contains("A module will run when it is switched on and its descriptor names an implementation script; otherwise skipReason is disabled (switched off, which wins when both apply) or not-implemented (switched on, no script named).", described, StringComparison.Ordinal);
        Assert.Contains("live prerequisites and the script file are checked when a drill runs, so a module that will run can still be skipped then", described, StringComparison.Ordinal);
        Assert.DoesNotContain("profile alone", described, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("it is switched on and its descriptor names an implementation script", members["willRun"], StringComparison.Ordinal);
        Assert.Contains("disabled when it is switched off, which wins when both apply, and not-implemented when it is switched on and names no script", members["skipReason"], StringComparison.Ordinal);
        Assert.DoesNotContain("profile alone", members["willRun"], StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task ScanModule_IsDescribedAsHoldingTheIdsOfTheDocumentationSurfaces_AndSoIsItsDocsField()
    {
        var schema = Data(await PostAsync("""{ __schema { queryType { fields { name description } } } }"""), "__schema");
        var detail = Data(await PostAsync("""{ __type(name: "ScanModuleDetail") { fields { name description } } }"""), "__type");

        var field = schema.GetProperty("queryType").GetProperty("fields").EnumerateArray().Single(candidate => candidate.GetProperty("name").GetString() == "scanModule");
        var docs = detail.GetProperty("fields").EnumerateArray().Single(candidate => candidate.GetProperty("name").GetString() == "docs");

        var described = Words(field.GetProperty("description").GetString());
        Assert.Contains("billing and the ids of the documentation surfaces it affects", described, StringComparison.Ordinal);
        Assert.DoesNotContain("link", described, StringComparison.OrdinalIgnoreCase);
        Assert.Equal("The documentation surfaces it affects, by id.", Words(docs.GetProperty("description").GetString()));
    }

    [Fact]
    public async Task TheTypesOfAModuleAndOfAProfileEntry_CarryNoMemberForTheScript()
    {
        // The script is read for the rule and kept inside the model: no field of either type is added or taken away.
        var module = Data(await PostAsync("""{ __type(name: "ScanModuleDetail") { fields { name } } }"""), "__type");
        var entry = Data(await PostAsync("""{ __type(name: "ScanProfileEntry") { fields { name } } }"""), "__type");

        Assert.Equal(
            ["appliesTo", "billing", "billingModel", "class", "defaults", "displayName", "docs", "egress", "group", "id", "identityRoles", "options", "prerequisiteKinds", "prerequisites", "priority", "status", "verdictSource", "weight"],
            module.GetProperty("fields").EnumerateArray().Select(field => field.GetProperty("name").GetString()!).Order(StringComparer.Ordinal));
        Assert.Equal(
            ["enabled", "id", "mode", "options", "required", "skipReason", "source", "willRun"],
            entry.GetProperty("fields").EnumerateArray().Select(field => field.GetProperty("name").GetString()!).Order(StringComparer.Ordinal));
    }

    // ---- who may ask: the development host signs everyone in, so a one-resolver executor is the only coverage of production behaviour

    private static readonly string[] AuthorizedFields = ["scanModules", "scanModule", "scanProfile", "drScanCoverage"];

    public static TheoryData<string> AuthorizedFieldNames => [.. AuthorizedFields];

    [Theory]
    [MemberData(nameof(AuthorizedFieldNames))]
    public async Task EveryScanField_RefusesAnAnonymousCaller_BeforeAnyServiceIsRead(string field)
    {
        var doubles = new Doubles();
        var executor = await doubles.BuildExecutorAsync();

        // ASP.NET Core hands GraphQL an unauthenticated principal for an anonymous HTTP request.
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
    [MemberData(nameof(AuthorizedFieldNames))]
    public async Task EveryScanField_ResolvesForAForgeReadRole(string field)
    {
        var doubles = new Doubles();
        var executor = await doubles.BuildExecutorAsync();
        var user = new ClaimsPrincipal(new ClaimsIdentity(
            [new Claim(ClaimTypes.Name, "operator"), new Claim(ClaimTypes.Role, ForgeRoles.Operator)],
            authenticationType: "Test"));

        var response = await ExecuteAsync(executor, Doubles.QueryOf(field), user);

        Assert.False(response.TryGetProperty("errors", out _), response.GetRawText());
        Assert.NotEqual(JsonValueKind.Null, response.GetProperty("data").GetProperty(field).ValueKind);
    }

    [Theory]
    [MemberData(nameof(AuthorizedFieldNames))]
    public async Task EveryScanField_RefusesAnAuthenticatedCallerWithoutAForgeRole(string field)
    {
        var doubles = new Doubles();
        var executor = await doubles.BuildExecutorAsync();
        var user = new ClaimsPrincipal(new ClaimsIdentity(
            [new Claim(ClaimTypes.Name, "caller")],
            authenticationType: "Test"));

        var response = await ExecuteAsync(executor, Doubles.QueryOf(field), user);
        var error = Assert.Single(response.GetProperty("errors").EnumerateArray());

        Assert.Equal("AUTH_NOT_AUTHORIZED", error.GetProperty("extensions").GetProperty("code").GetString());
        doubles.AssertNothingWasRead();
    }

    // ---- helpers

    private static async Task<JsonElement> ExecuteAsync(IRequestExecutor executor, string query, ClaimsPrincipal user)
    {
        var request = OperationRequestBuilder.New().SetDocument(query).SetUser(user).Build();
        var result = await executor.ExecuteAsync(request);
        using var document = JsonDocument.Parse(result.ToJson());
        return document.RootElement.Clone();
    }

    /// <summary>The three services the scan fields read, as doubles that answer from the real catalog and hold a record of every call.</summary>
    private sealed class Doubles
    {
        // Read once: the descriptors are files, and an executor is built for every test of the two groups above.
        private static readonly ScanCatalogService Real = ScanCatalogService.FromDefaultDirectory();

        public Doubles()
        {
            Catalog.Setup(service => service.ListAsync(null, null, null, It.IsAny<CancellationToken>())).Returns(() => Real.ListAsync());
            Catalog.Setup(service => service.GetAsync(Real.Modules[0].Id, It.IsAny<CancellationToken>())).Returns(() => Real.GetAsync(Real.Modules[0].Id));
            Catalog.Setup(service => service.ResolveProfile(ScanCellTypes.Forensic, null)).Returns(() => Real.ResolveProfile(ScanCellTypes.Forensic));
            DrService.Setup(service => service.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>())).ReturnsAsync(new DrScanCoverage
            {
                OperationId = "op-1",
                CellType = ScanCellTypes.Forensic,
                Overall = ScanOverallResults.Pass,
                SecurityHealth = 1,
                Modules = [],
                RecommendedNotRun = [],
            });
        }

        public Mock<IScanCatalogService> Catalog { get; } = new();

        public Mock<IManifestService> Manifests { get; } = new();

        public Mock<IDrValidationService> DrService { get; } = new();

        public static string QueryOf(string field) => field switch
        {
            "scanModules" => "{ scanModules(first: 1) { nodes { id } } }",
            "scanModule" => $$"""{ scanModule(id: "{{Real.Modules[0].Id}}") { id } }""",
            "scanProfile" => """{ scanProfile(cellType: "forensic") { source } }""",
            _ => """{ drScanCoverage(operationId: "op-1") { overall } }""",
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
                .AddSingleton(Manifests.Object)
                .AddSingleton(DrService.Object)
                .AddGraphQLServer()
                .AddQueryType<Query>()
                .AddTypeExtension<ScanQueries>()
                .AddAuthorization()
                .AddFiltering()
                .AddSorting()
                .AddJsonTypeConverter()
                .ModifyRequestOptions(options => options.ExecutionTimeout = TimeSpan.FromMinutes(10))
                .BuildRequestExecutorAsync();

        public void AssertNothingWasRead()
        {
            var calls = Catalog.Invocations.Concat(Manifests.Invocations).Concat(DrService.Invocations).Select(call => call.ToString()).ToList();
            Assert.True(calls.Count == 0, "a service was read: " + string.Join("; ", calls));
        }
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

    private async Task<Manifest> CreateManifestAsync(string yaml) =>
        await host.Services.GetRequiredService<IManifestService>().CreateAsync("cust-contoso", $"Scan fields {Guid.NewGuid():N}", yaml, Ct);

    private async Task<JsonElement> PostAsync(string graphql)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query = graphql }), Encoding.UTF8, "application/json");
        using var response = await host.Client.PostAsync("/graphql", content, Ct);
        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        return document.RootElement.Clone();
    }

    /// <summary>One demo host and one HTTP client, shared by the tests that only need a place to send queries.</summary>
    public sealed class GraphQlHost : IAsyncLifetime
    {
        private WebApplicationFactory<Program>? _factory;

        public HttpClient Client { get; private set; } = null!;

        public IServiceProvider Services => _factory!.Services;

        public ValueTask InitializeAsync()
        {
            _factory = TestHosts.Create("Staging", demoMode: true);
            Client = _factory.CreateClient();
            return ValueTask.CompletedTask;
        }

        public async ValueTask DisposeAsync()
        {
            Client?.Dispose();
            if (_factory is not null)
            {
                await _factory.DisposeAsync();
            }
        }
    }
}
