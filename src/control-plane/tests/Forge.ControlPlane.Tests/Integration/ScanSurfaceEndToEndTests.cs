using System.Globalization;
using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Mcp;
using Forge.ControlPlane.Mcp.Tools;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Forge.ControlPlane.Tests.Mcp;
using Forge.ControlPlane.Tests.Pages;
using Forge.ControlPlane.Tests.Services;
using HotChocolate.Types.Pagination;
using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;
using ModelContextProtocol;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;
using Xunit;

namespace Forge.ControlPlane.Tests.Integration;

// The scan surfaces, end to end. The focused tests cover the catalog, manifest rules, mapper, tools and fields, and two portal views.
// These tests start the real
// application in the way it is deployed for the demo (Staging with demo mode: the real wiring, the real catalog, the seeded drills)
// and ask the same question through every surface, so that a surface that is not wired, wired to the wrong thing or saying
// something else than the others fails here. They need no Azure and no network: the host is in process. This file is in
// Integration/ because the shared fixtures cover this boundary, but its classes are NOT tagged Category=Integration (the two Azure tests beside it are):
// the standard run, `dotnet test --filter "Category!=Integration"`, includes them.
//
// Where the expectation is not "the surfaces agree with each other", it comes from somewhere none of the surfaces reads:
//   - the descriptors of src/manifests/catalog/scan-engines (the source of truth, linked into the test output), for the catalog
//     and for what each CELL type does by default;
//   - the expectation files that the PowerShell scan profile resolver wrote (tests/scan-parity/fixtures/parity), for what a manifest
//     resolves to and for the words of every refusal, because the pipeline is the reference for the rules and the messages;
//   - the legacy ManifestService refusal messages for a manifest in the demo recovery shape;
//   - the shared fixture expectations for the three seeded drills.

/// <summary>One demo host, one connected MCP client and one HTTP client for GraphQL, shared by the tests of a class.</summary>
public sealed class ScanSurfaceHost : IAsyncLifetime
{
    private WebApplicationFactory<Program>? _factory;

    public McpClient Client { get; private set; } = null!;

    public HttpClient Http { get; private set; } = null!;

    public IServiceProvider Services => _factory!.Services;

    public async ValueTask InitializeAsync()
    {
        _factory = TestHosts.Create("Staging", demoMode: true);
        Client = await McpTestClient.ConnectAsync(_factory, token: null);
        Http = _factory.CreateClient();
    }

    public async ValueTask DisposeAsync()
    {
        Http?.Dispose();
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

/// <summary>
/// The files the expectations are read from, which no surface under test reads: the shared profile fixtures of scan fixture implementation, what the
/// PowerShell resolver answered for each in every CELL type, and the descriptors of the source of truth.
/// </summary>
internal static class ScanReferences
{
    private static readonly string Fixtures = Path.Combine(AppContext.BaseDirectory, "ScanFixtures");

    /// <summary>The words of a failed option rule differ between Test-Json and the control plane, so only the module and the option are compared.</summary>
    private static readonly Regex OptionRule = new(@"^(Module '[^']*': option '[^']*' is invalid): .*$", RegexOptions.CultureInvariant | RegexOptions.Singleline);

    /// <summary>Every shared profile fixture, by name, in ordinal order.</summary>
    public static IReadOnlyList<string> ProfileNames { get; } =
        Directory.Exists(Path.Combine(Fixtures, "profiles"))
            ? [.. Directory.EnumerateFiles(Path.Combine(Fixtures, "profiles"), "*.json").Select(file => Path.GetFileNameWithoutExtension(file)).Order(StringComparer.Ordinal)]
            : [];

    /// <summary>The descriptors of the source of truth, parsed, in id order.</summary>
    public static IReadOnlyList<JsonElement> Descriptors { get; } = ReadDescriptors();

    /// <summary>Whether the module will run when it is switched on or off as given: switched on, and a script named in its descriptor (read from the file).</summary>
    public static bool WillRun(JsonElement descriptor, bool enabled) => enabled && ScanSourceCatalog.DeclaresScript(descriptor);

    /// <summary>Why the module will not run, in the words of the contract: being switched off wins over naming no script.</summary>
    public static string? SkipReason(JsonElement descriptor, bool enabled) => !enabled ? "disabled" : ScanSourceCatalog.DeclaresScript(descriptor) ? null : "not-implemented";

    /// <summary>The profile of a fixture as one line of JSON, which a YAML flow mapping reads as it is.</summary>
    public static string ProfileJson(string fixture)
    {
        using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(Fixtures, "profiles", fixture + ".json")));
        return JsonSerializer.Serialize(document.RootElement);
    }

    /// <summary>A manifest in the demo recovery shape whose spec.modules is the profile of the fixture.</summary>
    public static string ManifestOf(string fixture) => "recovery:\n  mode: basic\nspec:\n  modules: " + ProfileJson(fixture) + "\n";

    /// <summary>What the PowerShell resolver answered for the fixture in one CELL type.</summary>
    public static JsonElement ExpectedFor(string fixture, string cellType)
    {
        using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(Fixtures, "parity", fixture + ".expected.json")));
        return document.RootElement.GetProperty("results").GetProperty(cellType).Clone();
    }

    public static bool IsValidIn(string fixture, string cellType) => ExpectedFor(fixture, cellType).GetProperty("valid").GetBoolean();

    /// <summary>
    /// The refusals the resolver gave a fixture, when it gave the same list in every CELL type: those are the fixtures that a manifest
    /// is refused for whatever CELL type it is judged for, which is how a manifest is validated (it has no CELL type). Otherwise null.
    /// </summary>
    public static IReadOnlyList<string>? ManifestRefusals(string fixture)
    {
        List<string>? first = null;
        foreach (var cellType in ScanCellTypes.All)
        {
            var expected = ExpectedFor(fixture, cellType);
            if (expected.GetProperty("valid").GetBoolean())
            {
                return null;
            }

            var errors = expected.GetProperty("errors").EnumerateArray().Select(error => error.GetString()!).ToList();
            if (first is null)
            {
                first = errors;
            }
            else if (!first.SequenceEqual(errors, StringComparer.Ordinal))
            {
                return null;
            }
        }

        return first;
    }

    /// <summary>The fixtures that are valid in every CELL type.</summary>
    public static IReadOnlyList<string> ValidEverywhere { get; } = [.. ProfileNames.Where(name => ScanCellTypes.All.All(cellType => IsValidIn(name, cellType)))];

    /// <summary>The fixtures that are refused, with one list of messages, in every CELL type.</summary>
    public static IReadOnlyList<string> RefusedEverywhere { get; } = [.. ProfileNames.Where(name => ManifestRefusals(name) is not null)];

    /// <summary>A message without the words of an option rule, which are worded differently by the two resolvers.</summary>
    public static string RuleFree(string message) => OptionRule.Replace(message, "$1");

    /// <summary>The messages of a refusal that the control plane joins with a semicolon, each without the words of its option rule.</summary>
    public static string[] RuleFreeMessages(string joined) => [.. joined.Split("; ").Select(RuleFree)];

    /// <summary>Whether two JSON values are the same value; numbers are compared as numbers, not as text.</summary>
    public static bool JsonEqual(JsonElement left, JsonElement right)
    {
        if (left.ValueKind != right.ValueKind)
        {
            return false;
        }

        return left.ValueKind switch
        {
            JsonValueKind.Object => left.EnumerateObject().Select(property => property.Name).Order(StringComparer.Ordinal).SequenceEqual(right.EnumerateObject().Select(property => property.Name).Order(StringComparer.Ordinal), StringComparer.Ordinal)
                && left.EnumerateObject().All(property => JsonEqual(property.Value, right.GetProperty(property.Name))),
            JsonValueKind.Array => left.GetArrayLength() == right.GetArrayLength() && left.EnumerateArray().Zip(right.EnumerateArray()).All(pair => JsonEqual(pair.First, pair.Second)),
            JsonValueKind.String => string.Equals(left.GetString(), right.GetString(), StringComparison.Ordinal),
            JsonValueKind.Number => left.GetDecimal() == right.GetDecimal(),
            _ => true,
        };
    }

    private static List<JsonElement> ReadDescriptors()
    {
        var folder = Path.Combine(AppContext.BaseDirectory, "ScanCatalog", "source");
        if (!Directory.Exists(folder))
        {
            return [];
        }

        var descriptors = new List<JsonElement>();
        foreach (var file in Directory.EnumerateFiles(folder, "*.json"))
        {
            using var document = JsonDocument.Parse(File.ReadAllText(file));
            descriptors.Add(document.RootElement.Clone());
        }

        return [.. descriptors.OrderBy(descriptor => descriptor.GetProperty("id").GetString(), StringComparer.Ordinal)];
    }
}

/// <summary>
/// The tools, the GraphQL fields and the manifest rules of the scan surfaces, over the real host. Each test asks one question of every
/// surface that can answer it. The data is read from the services and the files at run time, so a descriptor or a seed that changes
/// does not need an edit here.
/// </summary>
public sealed class ScanSurfaceEndToEndTests(ScanSurfaceHost host) : IClassFixture<ScanSurfaceHost>
{
    private const string ListTool = "scan_module_list";
    private const string GetTool = "scan_module_get";
    private const string ResolveTool = "scan_profile_resolve";
    private const string CoverageTool = "dr_scan_coverage";

    private const string SummaryFields = "id displayName priority group status class appliesTo billingModel prerequisiteKinds defaults { key value { enabled mode required } }";
    private const string DetailFields = SummaryFields + " verdictSource weight billing { model unit notes } options { defaults schema } prerequisites { id kind description values } egress identityRoles { kind name scope actions reason } docs";
    private const string ProfileFields = "cellType source passThroughKeys warnings entries { id enabled mode required source willRun skipReason options { key value } }";
    private const string CoverageFields = "operationId cellType overall securityHealth recommendedNotRun modules { id mode required state fraction reason findingCounts { critical high medium low info } }";

    // Legacy ManifestService refusal messages for a manifest in the demo recovery shape. ScanModuleValidationTests pins them, and
    // ManifestServicePublishTests refuses the same "junk: true" manifest but asserts only the refusal type.
    private const string MissingRecovery = "Missing required 'recovery:' section.";
    private const string MissingMode = "Missing required 'mode:' field in recovery section.";

    private const string ValidationCode = "VALIDATION: ";

    private static readonly string[] ScanToolNames = [ListTool, GetTool, ResolveTool, CoverageTool];

    // The three seeded drills carry complete, partial, and failed scan coverage. Modules are listed by ID. Their fractions are 1 for a
    // complete module, one half for the module awaiting a scan, and 0 for the disabled module.
    private static readonly (string Id, string CellType, string Overall, double Health, (string Module, string State, string? Reason, double Fraction)[] Modules)[] SeededDrills =
    [
        ("op-001", ScanCellTypes.RecoveryTwinPersistent, ScanOverallResults.Pass, 0.96,
            [("defender-posture", ScanCoverageStates.Complete, null, 1), ("defender-storage-scan", ScanCoverageStates.Complete, null, 1), ("defender-ti", ScanCoverageStates.Complete, null, 1)]),
        ("op-003", ScanCellTypes.RecoveryTwinPersistent, ScanOverallResults.Partial, 0.72,
            [("defender-agentless-vm", ScanCoverageStates.Partial, "awaiting-scan", 0.5), ("defender-posture", ScanCoverageStates.Complete, null, 1), ("defender-storage-scan", ScanCoverageStates.Complete, null, 1), ("defender-ti", ScanCoverageStates.Skipped, "disabled", 0)]),
        ("op-004", ScanCellTypes.ValidationTwin, ScanOverallResults.Fail, 0.41,
            [("defender-posture", ScanCoverageStates.Complete, null, 1), ("defender-storage-scan", ScanCoverageStates.Complete, null, 1), ("defender-ti", ScanCoverageStates.Complete, null, 1)]),
    ];

    public static TheoryData<string> CellTypes => [.. ScanCellTypes.All];

    public static TheoryData<int> PageSizes => [1, 2, 7, McpPaging.MaxLimit];

    // GraphQL has its own ceiling: the default of the paging that Hot Chocolate adds (50), below the tools' 100.
    public static TheoryData<int> GraphQlPageSizes => [1, 2, 7, PagingDefaults.MaxPageSize];

    public static TheoryData<string> Filters => ["priority", "moduleClass", "status"];

    public static TheoryData<string> Drills => [.. SeededDrills.Select(drill => drill.Id)];

    public static TheoryData<string> AllFixtures => [.. ScanReferences.ProfileNames];

    public static TheoryData<string> RefusedFixtures => [.. ScanReferences.RefusedEverywhere];

    public static TheoryData<string> ValidFixtures => [.. ScanReferences.ValidEverywhere];

    private static CancellationToken Ct => Xunit.TestContext.Current.CancellationToken;

    private IScanCatalogService Catalog => host.Services.GetRequiredService<IScanCatalogService>();

    private IManifestService Manifests => host.Services.GetRequiredService<IManifestService>();

    private IDrValidationService DrService => host.Services.GetRequiredService<IDrValidationService>();

    // ---- what the host serves

    [Fact]
    public async Task ToolsList_HasTheFourScanTools_EachReadOnly_AndServesEveryToolTheAssemblyDeclares()
    {
        var served = (await host.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(tool => tool.Name, StringComparer.Ordinal);

        Assert.All(ScanToolNames, name => Assert.True(served.ContainsKey(name), $"tools/list does not hold {name}"));
        Assert.All(ScanToolNames, name => Assert.True(served[name].ProtocolTool.Annotations?.ReadOnlyHint, $"{name} must be marked read-only"));
        // A tool that is declared and not registered is a tool no agent can call: the served set is the declared set, no more and no less.
        Assert.Equal(DeclaredToolNames().Order(StringComparer.Ordinal), served.Keys.Order(StringComparer.Ordinal));
        // The baseline is every tool that is not one of the four, counted from the code, never typed.
        var baseline = DeclaredToolNames().Count(name => !ScanToolNames.Contains(name));
        Assert.Equal(baseline + ScanToolNames.Length, served.Count);
    }

    [Fact]
    public async Task ToolDescriptions_AreBuiltFromTheConstantsClasses_AndOfferEveryValueTheServicesAccept()
    {
        var tools = (await host.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(tool => tool.Name, StringComparer.Ordinal);
        var catalog = Catalog.Modules;
        var offers = new (string Tool, string Argument, string Names, IReadOnlyList<string> Values, IEnumerable<string> InUse)[]
        {
            (ListTool, "priority", ScanPriorities.Names, ScanPriorities.All, catalog.Select(module => module.Priority)),
            (ListTool, "moduleClass", ScanModuleClasses.Names, ScanModuleClasses.All, catalog.Select(module => module.Class)),
            (ListTool, "status", ScanModuleStatuses.Names, ScanModuleStatuses.All, catalog.Select(module => module.Status)),
            (ResolveTool, "cellType", ScanCellTypes.Names, ScanCellTypes.All, catalog.SelectMany(module => module.Defaults.Keys)),
        };

        var refused = new List<string>();
        foreach (var (tool, argument, names, values, inUse) in offers)
        {
            var description = Describe(tools[tool], argument);
            // Built from the constants class: its whole list, in its order, and not a list typed by hand in the tool.
            Assert.Contains(names, description, StringComparison.Ordinal);
            // Every value the catalog data uses is one the description offers.
            Assert.All(inUse.Distinct(StringComparer.Ordinal), value => Assert.Contains(value, description, StringComparison.Ordinal));
            // Every value the description offers is one the tool takes, through the real endpoint.
            foreach (var value in values)
            {
                var arguments = tool == ResolveTool ? new Dictionary<string, object?> { [argument] = value } : new Dictionary<string, object?> { [argument] = value, ["limit"] = 1 };
                var response = await host.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);
                if (response.IsError == true)
                {
                    refused.Add($"{tool}({argument}={value}): {Text(response)}");
                }
            }
        }

        Assert.Empty(refused);
        Assert.Contains(ScanModes.Names, tools[ResolveTool].Description, StringComparison.Ordinal);
        // The refusal of a value that is not offered names the same list, so what an agent reads before the call and after it agree.
        var unknown = await CallFailingAsync(ResolveTool, new() { ["cellType"] = "mars" });
        Assert.Equal($"VALIDATION: Unknown CELL type 'mars'. Valid values: {ScanCellTypes.Names}.", unknown);
    }

    [Fact]
    public async Task PlatformCapabilities_ReportsTheScanDomainAndTheNewDrTool_AndATotalOfTheBaselinePlusFour()
    {
        var served = (await host.Client.ListToolsAsync(cancellationToken: Ct)).Select(tool => tool.Name).ToList();
        var baseline = DeclaredToolNames().Count(name => !ScanToolNames.Contains(name));

        var capabilities = await CallAsync("platform_capabilities");

        var domains = capabilities.GetProperty("toolDomains").EnumerateArray().ToDictionary(domain => domain.GetProperty("domain").GetString()!, StringComparer.Ordinal);
        Assert.Equal(baseline + ScanToolNames.Length, capabilities.GetProperty("totalTools").GetInt32());
        Assert.Equal(capabilities.GetProperty("totalTools").GetInt32(), domains.Values.Sum(domain => domain.GetProperty("toolCount").GetInt32()));
        Assert.True(domains.ContainsKey("scan"), "platform_capabilities reports no scan domain");
        Assert.Equal(3, domains["scan"].GetProperty("toolCount").GetInt32());
        Assert.Equal("Scan engine modules, profiles and coverage", domains["scan"].GetProperty("description").GetString());
        // dr_scan_coverage is in the dr domain, by the text before its first underscore, and the domain counts it.
        Assert.Contains(CoverageTool, served);
        Assert.Equal(served.Count(name => name.StartsWith("dr_", StringComparison.Ordinal)), domains["dr"].GetProperty("toolCount").GetInt32());
    }

    // ---- the catalog, through scan_module_list and scan_module_get

    [Theory]
    [MemberData(nameof(PageSizes))]
    public async Task ScanModuleList_WalkedPageByPage_ReturnsExactlyTheCatalogServicesModules_OnceEach_InItsOrder(int limit)
    {
        var expected = await Catalog.ListAsync(ct: Ct);
        Assert.True(expected.Count >= 3, "the catalog should hold enough modules to page over");

        var (items, pages) = await WalkAsync(ListTool, [], limit);

        Assert.Equal(expected.Select(module => module.Id), items.Select(Id));
        Assert.Equal((expected.Count + limit - 1) / limit, pages.Count);
        Assert.All(pages, page => Assert.Equal(expected.Count, page.GetProperty("total").GetInt32()));
        Assert.All(pages, page => Assert.Equal(limit, page.GetProperty("limit").GetInt32()));
        Assert.All(pages.Take(pages.Count - 1), page => Assert.Equal(limit, page.GetProperty("items").GetArrayLength()));
        for (var index = 0; index < expected.Count; index++)
        {
            AssertSame($"the item for {expected[index].Id}", ToNode(expected[index]), JsonNode.Parse(items[index].GetRawText()));
        }
    }

    [Theory]
    [MemberData(nameof(Filters))]
    public async Task ScanModuleList_EveryValueOfAFilter_ReturnsExactlyTheModulesTheServiceFilters_AndEveryModuleIsInOneGroup(string filter)
    {
        var all = await Catalog.ListAsync(ct: Ct);
        var values = filter switch
        {
            "priority" => ScanPriorities.All,
            "moduleClass" => ScanModuleClasses.All,
            _ => ScanModuleStatuses.All,
        };

        var seen = new List<string>();
        foreach (var value in values)
        {
            var expected = (await Catalog.ListAsync(
                priority: filter == "priority" ? value : null,
                moduleClass: filter == "moduleClass" ? value : null,
                status: filter == "status" ? value : null,
                ct: Ct)).Select(module => module.Id).ToList();

            var (items, pages) = await WalkAsync(ListTool, new() { [filter] = value }, limit: 2);

            Assert.Equal(expected, items.Select(Id));
            Assert.All(pages, page => Assert.Equal(expected.Count, page.GetProperty("total").GetInt32()));
            if (expected.Count == 0)
            {
                // An empty page that says nothing reads as a failure to an agent: it says what was searched.
                Assert.False(string.IsNullOrWhiteSpace(Assert.Single(pages).GetProperty("message").GetString()), $"{filter}={value} matches nothing and says nothing");
            }

            seen.AddRange(expected);
        }

        Assert.Equal(all.Select(module => module.Id).Order(StringComparer.Ordinal), seen.Order(StringComparer.Ordinal));
    }

    [Fact]
    public async Task ScanModuleList_AndScanModuleGet_AgreeWithTheDescriptorsOfTheSourceOfTruth()
    {
        var descriptors = ScanReferences.Descriptors;
        Assert.True(descriptors.Count >= 3, "the source descriptors are not linked into the test output");

        var (items, _) = await WalkAsync(ListTool, [], McpPaging.MaxLimit);

        Assert.Equal(descriptors.Select(descriptor => Text(descriptor, "id")), items.Select(Id));
        for (var index = 0; index < descriptors.Count; index++)
        {
            var descriptor = descriptors[index];
            var id = Text(descriptor, "id");
            var summary = items[index];
            var detail = await CallAsync(GetTool, new() { ["scanModuleId"] = id });

            foreach (var reply in new[] { summary, detail })
            {
                Assert.Equal((Text(descriptor, "displayName"), Text(descriptor, "priority"), Text(descriptor, "group"), Text(descriptor, "status"), Text(descriptor, "class")),
                    (Text(reply, "displayName"), Text(reply, "priority"), Text(reply, "group"), Text(reply, "status"), Text(reply, "class")));
                Assert.Equal(descriptor.GetProperty("appliesTo").EnumerateArray().Select(item => item.GetString()), reply.GetProperty("appliesTo").EnumerateArray().Select(item => item.GetString()));
                Assert.Equal(Text(descriptor.GetProperty("billing"), "model"), Text(reply, "billingModel"));
                foreach (var cellType in ScanCellTypes.All)
                {
                    var wanted = descriptor.GetProperty("defaults").GetProperty("byCellType").GetProperty(cellType);
                    var got = reply.GetProperty("defaults").GetProperty(cellType);
                    Assert.Equal((wanted.GetProperty("enabled").GetBoolean(), Text(wanted, "mode"), wanted.GetProperty("required").GetBoolean()), (got.GetProperty("enabled").GetBoolean(), Text(got, "mode"), got.GetProperty("required").GetBoolean()));
                }
            }

            Assert.Equal(descriptor.GetProperty("weight").GetDecimal(), detail.GetProperty("weight").GetDecimal());
            Assert.Equal(Text(descriptor, "verdictSource"), Text(detail, "verdictSource"));
            Assert.Equal(descriptor.GetProperty("egress").EnumerateArray().Select(item => item.GetString()), detail.GetProperty("egress").EnumerateArray().Select(item => item.GetString()));
            Assert.Equal(descriptor.GetProperty("docs").EnumerateArray().Select(item => item.GetString()), detail.GetProperty("docs").EnumerateArray().Select(item => item.GetString()));
            Assert.Equal(descriptor.GetProperty("prerequisites").EnumerateArray().Select(item => (Text(item, "id"), Text(item, "kind"), Text(item, "description"))), detail.GetProperty("prerequisites").EnumerateArray().Select(item => (Text(item, "id"), Text(item, "kind"), Text(item, "description"))));
            Assert.Equal(descriptor.GetProperty("identityRoles").EnumerateArray().Select(item => (Text(item, "kind"), Text(item, "name"), Text(item, "scope"), Text(item, "reason"))), detail.GetProperty("identityRoles").EnumerateArray().Select(item => (Text(item, "kind"), Text(item, "name"), Text(item, "scope"), Text(item, "reason"))));
            Assert.True(ScanReferences.JsonEqual(descriptor.GetProperty("options").GetProperty("schema"), detail.GetProperty("options").GetProperty("schema")), $"{id}: the options schema is not the descriptor's");
            Assert.True(ScanReferences.JsonEqual(descriptor.GetProperty("options").GetProperty("defaults"), detail.GetProperty("options").GetProperty("defaults")), $"{id}: the option defaults are not the descriptor's");
        }
    }

    [Fact]
    public async Task ScanModuleGet_ForEveryModuleOfTheCatalog_IsTheCatalogServicesDetail()
    {
        foreach (var module in Catalog.Modules)
        {
            var reply = await CallAsync(GetTool, new() { ["scanModuleId"] = module.Id });

            AssertSame($"scan_module_get for {module.Id}", ToNode(await Catalog.GetAsync(module.Id, Ct)), JsonNode.Parse(reply.GetRawText()));
        }
    }

    [Fact]
    public async Task AnUnknownScanModule_AndAnUnknownManifest_AreNotFound_InTheSameWordsByTheToolAndByTheField()
    {
        const string module = "no-such-scan-module";
        const string manifest = "mfst-nobody";

        var moduleViaTool = await CallFailingAsync(GetTool, new() { ["scanModuleId"] = module });
        var moduleViaGraphQl = SingleError(await GraphQlAsync($$"""{ scanModule(id: "{{module}}") { id } }"""));
        var manifestViaTool = await CallFailingAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.ValidationTwin, ["manifestId"] = manifest });
        var manifestViaGraphQl = SingleError(await GraphQlAsync($$"""{ scanProfile(cellType: "{{ScanCellTypes.ValidationTwin}}", manifestId: "{{manifest}}") { cellType } }"""));

        Assert.Equal($"NOT_FOUND: {Message(moduleViaGraphQl)}", moduleViaTool);
        Assert.Equal("NOT_FOUND", Code(moduleViaGraphQl));
        Assert.Contains(module, moduleViaTool, StringComparison.Ordinal);
        Assert.Equal($"NOT_FOUND: {Message(manifestViaGraphQl)}", manifestViaTool);
        Assert.Equal("NOT_FOUND", Code(manifestViaGraphQl));
        Assert.Contains(manifest, manifestViaTool, StringComparison.Ordinal);
    }

    [Fact]
    public async Task AnUnknownId_IsEchoedSafely_AControlCharacterAsAQuestionMarkAndALongOneCut_InTheSameWordsByTheToolAndByTheField()
    {
        // Text that a caller chose is not echoed as it came (ScanText.Safe): each control or invisible character shows as ?, and more than 64
        // characters are cut and followed by "...", so a message can neither hide a difference nor grow without bound. The longest
        // id is the longest that the tools take at all (McpArgumentGuard); GraphQL has no such limit, and says the same words.
        var cases = new (string Id, string Visible)[]
        {
            ("mfst-nobody", "mfst-nobody"),
            ("mfst-bell\u0007-line\r\nbreak-zero\u200bwidth", "mfst-bell?-line??break-zero?width"),
            (new string('m', McpArgumentGuard.MaxTextLength), new string('m', 64) + "..."),
        };

        foreach (var (id, visible) in cases)
        {
            var manifestViaTool = await CallFailingAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.ValidationTwin, ["manifestId"] = id });
            var manifestViaGraphQl = SingleError(await GraphQlAsync(
                $"query($id: String!) {{ scanProfile(cellType: \"{ScanCellTypes.ValidationTwin}\", manifestId: $id) {{ cellType }} }}", new() { ["id"] = id }));
            var moduleViaTool = await CallFailingAsync(GetTool, new() { ["scanModuleId"] = id });
            var moduleViaGraphQl = SingleError(await GraphQlAsync("query($id: String!) { scanModule(id: $id) { id } }", new() { ["id"] = id }));

            Assert.Equal($"NOT_FOUND: Manifest '{visible}' not found.", manifestViaTool);
            Assert.Equal(("NOT_FOUND", $"Manifest '{visible}' not found."), (Code(manifestViaGraphQl), Message(manifestViaGraphQl)));
            Assert.Equal($"NOT_FOUND: Scan module '{visible}' not found.", moduleViaTool);
            Assert.Equal(("NOT_FOUND", $"Scan module '{visible}' not found."), (Code(moduleViaGraphQl), Message(moduleViaGraphQl)));
            // The same, as what the words may hold and how long they may be, whatever the id.
            foreach (var words in new[] { manifestViaTool, Message(manifestViaGraphQl)!, moduleViaTool, Message(moduleViaGraphQl)! })
            {
                Assert.DoesNotContain(words, character => char.IsControl(character) || char.GetUnicodeCategory(character) == UnicodeCategory.Format);
                Assert.InRange(words.Length, 1, 200);
            }
        }
    }

    // ---- scan_profile_resolve

    [Theory]
    [MemberData(nameof(CellTypes))]
    public async Task ScanProfileResolve_ForEachCellType_EqualsTheCatalogServicesResolution(string cellType)
    {
        var reply = await CallAsync(ResolveTool, new() { ["cellType"] = cellType });

        AssertSame($"the profile of {cellType}", ToNode(Catalog.ResolveProfile(cellType)), JsonNode.Parse(reply.GetRawText()));
    }

    [Theory]
    [MemberData(nameof(CellTypes))]
    public async Task ScanProfileResolve_ForEachCellType_IsWhatTheDescriptorsOfTheSourceOfTruthSayThatTypeDoesByDefault(string cellType)
    {
        var reply = await CallAsync(ResolveTool, new() { ["cellType"] = cellType });

        Assert.Equal((cellType, ScanProfileSources.Defaults), (Text(reply, "cellType"), Text(reply, "source")));
        Assert.Empty(reply.GetProperty("passThroughKeys").EnumerateArray());
        Assert.Empty(reply.GetProperty("warnings").EnumerateArray());
        var entries = reply.GetProperty("entries").EnumerateArray().ToList();
        Assert.Equal(ScanReferences.Descriptors.Select(descriptor => Text(descriptor, "id")), entries.Select(Id));
        foreach (var (descriptor, entry) in ScanReferences.Descriptors.Zip(entries))
        {
            var id = Text(descriptor, "id");
            var wanted = descriptor.GetProperty("defaults").GetProperty("byCellType").GetProperty(cellType);
            var enabled = wanted.GetProperty("enabled").GetBoolean();
            // Whether it will run is read from the descriptor itself: switched on, and a script named there.
            Assert.Equal((enabled, Text(wanted, "mode"), wanted.GetProperty("required").GetBoolean(), ScanEntrySources.Default, ScanReferences.WillRun(descriptor, enabled)),
                (entry.GetProperty("enabled").GetBoolean(), Text(entry, "mode"), entry.GetProperty("required").GetBoolean(), Text(entry, "source"), entry.GetProperty("willRun").GetBoolean()));
            Assert.Equal(ScanReferences.SkipReason(descriptor, enabled), entry.TryGetProperty("skipReason", out var reason) ? reason.GetString() : null);
            Assert.True(ScanReferences.JsonEqual(descriptor.GetProperty("options").GetProperty("defaults"), entry.GetProperty("options")), $"{cellType}/{id}: the options are not the descriptor's defaults");
        }
    }

    [Theory]
    [MemberData(nameof(AllFixtures))]
    public async Task ScanProfileResolve_OfASharedFixtureProfile_SaysWhatTheResolverOfThePipelineSaid_InEveryCellType(string fixture)
    {
        var manifest = await CreateManifestAsync(ScanReferences.ManifestOf(fixture));

        foreach (var cellType in ScanCellTypes.All)
        {
            var expected = ScanReferences.ExpectedFor(fixture, cellType);
            var arguments = new Dictionary<string, object?> { ["cellType"] = cellType, ["manifestId"] = manifest.Id };
            if (!expected.GetProperty("valid").GetBoolean())
            {
                // A profile the pipeline refuses is refused by the tool with the same messages, joined as the services join them.
                var refusal = await CallFailingAsync(ResolveTool, arguments);

                Assert.StartsWith(ValidationCode, refusal, StringComparison.Ordinal);
                Assert.Equal(
                    expected.GetProperty("errors").EnumerateArray().Select(error => ScanReferences.RuleFree(error.GetString()!)),
                    ScanReferences.RuleFreeMessages(refusal[ValidationCode.Length..]));
                continue;
            }

            AssertResolution($"{fixture} in {cellType}", expected, await CallAsync(ResolveTool, arguments));
        }
    }

    [Fact]
    public async Task ScanProfileResolve_WithAManifest_IsTheSameThroughTheToolTheGraphQlFieldAndTheService()
    {
        var module = Catalog.Modules[0];
        var misspelt = module.Id + "x";
        var manifest = await CreateManifestAsync($"recovery:\n  mode: basic\nspec:\n  modules:\n    {module.Id}:\n      enabled: false\n    {misspelt}:\n      enabled: true\n");

        foreach (var cellType in ScanCellTypes.All)
        {
            var viaService = ToNode(await Manifests.ResolveScanProfileAsync(manifest.Id, cellType, Ct));
            var viaTool = JsonNode.Parse((await CallAsync(ResolveTool, new() { ["cellType"] = cellType, ["manifestId"] = manifest.Id })).GetRawText());
            var viaGraphQl = ProfileOf(Data(await GraphQlAsync($$"""{ scanProfile(cellType: "{{cellType}}", manifestId: "{{manifest.Id}}") { {{ProfileFields}} } }"""), "scanProfile"));

            AssertSame($"the tool and the service for {cellType}", viaService, viaTool);
            AssertSame($"the GraphQL field and the tool for {cellType}", viaTool, viaGraphQl);
            Assert.Equal(ScanProfileSources.Overrides, viaTool!["source"]!.GetValue<string>());
            Assert.Equal([misspelt], viaTool["passThroughKeys"]!.AsArray().Select(key => key!.GetValue<string>()));
            // The wording of the hint is the pipeline's (valid-typo-warning in the parity expectations).
            Assert.Equal([$"Module key '{misspelt}' is not a scan module and passes through unchanged; did you mean '{module.Id}'?"], viaTool["warnings"]!.AsArray().Select(warning => warning!.GetValue<string>()));
            var changed = viaTool["entries"]!.AsArray().Single(entry => entry!["id"]!.GetValue<string>() == module.Id)!;
            Assert.Equal((false, false, ScanSkipReasons.Disabled, ScanEntrySources.Override), (changed["enabled"]!.GetValue<bool>(), changed["willRun"]!.GetValue<bool>(), changed["skipReason"]!.GetValue<string>(), changed["source"]!.GetValue<string>()));
        }
    }

    // ---- dr_scan_coverage

    [Theory]
    [MemberData(nameof(Drills))]
    public async Task DrScanCoverage_ForEachSeededDrill_EqualsTheMapperOutput(string operationId)
    {
        var expected = ScanCoverageMapper.FromArtifacts(DemoScanSamples.Stage4(operationId), DemoScanSamples.Stage6(operationId), operationId);
        Assert.NotNull(expected);

        var reply = await CallAsync(CoverageTool, new() { ["operationId"] = operationId });

        AssertSame($"the coverage of {operationId}", ToNode(new DrScanCoverageReply(expected, null)), JsonNode.Parse(reply.GetRawText()));
    }

    [Theory]
    [MemberData(nameof(Drills))]
    public async Task DrScanCoverage_ForEachSeededDrill_ReadsAsThePlanSaysItDoes(string operationId)
    {
        var (_, cellType, overall, health, modules) = SeededDrills.Single(drill => drill.Id == operationId);

        var coverage = (await CallAsync(CoverageTool, new() { ["operationId"] = operationId })).GetProperty("coverage");

        Assert.Equal((operationId, cellType, overall, health), (Text(coverage, "operationId"), Text(coverage, "cellType"), Text(coverage, "overall"), coverage.GetProperty("securityHealth").GetDouble()));
        var rows = coverage.GetProperty("modules").EnumerateArray().ToList();
        Assert.Equal(modules.Select(module => (module.Module, module.State, module.Reason, module.Fraction)), rows.Select(row => (Id(row), Text(row, "state"), row.TryGetProperty("reason", out var reason) ? reason.GetString() : null, row.GetProperty("fraction").GetDouble())));
        // Only a whole scope is complete, whatever the seed says; the mapper enforces that contract after reading the seed.
        Assert.All(rows, row => Assert.True(Text(row, "state") != ScanCoverageStates.Complete || row.GetProperty("fraction").GetDouble() == 1, $"{Id(row)} reads complete with a share below 1"));
        // A disabled recommended module is a skipped row of its own, so nothing is left over.
        Assert.Empty(coverage.GetProperty("recommendedNotRun").EnumerateArray());
        if (operationId == "op-004")
        {
            var gate = coverage.GetProperty("modules").EnumerateArray().Single(row => Id(row) == "defender-storage-scan");
            Assert.Equal(ScanModes.Gate, Text(gate, "mode"));
            var counts = gate.GetProperty("findingCounts");
            Assert.Equal((0, 1, 1, 0, 0), (counts.GetProperty("critical").GetInt32(), counts.GetProperty("high").GetInt32(), counts.GetProperty("medium").GetInt32(), counts.GetProperty("low").GetInt32(), counts.GetProperty("info").GetInt32()));
        }
    }

    [Fact]
    public async Task TheDrillsThatCarryScanCoverage_AreExactlyTheThreeThePlanSeeds()
    {
        var withCoverage = (await DrService.ListAllAsync(ct: Ct)).Where(operation => operation.ScanCoverage is not null).Select(operation => operation.Id);

        Assert.Equal(SeededDrills.Select(drill => drill.Id).Order(StringComparer.Ordinal), withCoverage.Order(StringComparer.Ordinal));
    }

    [Fact]
    public async Task DrScanCoverage_OfADrillWithoutCoverage_SaysSo_AndOfADrillThatHasNotSucceeded_IsRefusedByEverySurfaceInTheSameWords()
    {
        var all = await DrService.ListAllAsync(ct: Ct);
        var without = all.First(operation => operation.Status == OperationStatus.Succeeded && operation.ScanCoverage is null);

        var reply = await CallAsync(CoverageTool, new() { ["operationId"] = without.Id });

        Assert.False(reply.TryGetProperty("coverage", out _), "a drill without coverage must not carry an invented one");
        Assert.Equal(DrScanCoverageReply.NoCoverageMessage, Text(reply, "message"));
        Assert.Equal(JsonValueKind.Null, Data(await GraphQlAsync($$"""{ drScanCoverage(operationId: "{{without.Id}}") { overall } }"""), "drScanCoverage").ValueKind);

        var notYet = all.Where(operation => operation.Status != OperationStatus.Succeeded).Select(operation => operation.Id).Append("op-nobody").ToList();
        Assert.True(notYet.Count >= 3, "the seeds should hold drills in more than one state that is not a success");
        foreach (var id in notYet)
        {
            var viaTool = await CallFailingAsync(CoverageTool, new() { ["operationId"] = id });
            var viaGraphQl = SingleError(await GraphQlAsync($$"""{ drScanCoverage(operationId: "{{id}}") { overall } }"""));

            var code = id == "op-nobody" ? "NOT_FOUND" : "BUSINESS_RULE";
            Assert.Equal($"{code}: {Message(viaGraphQl)}", viaTool);
            Assert.Equal(code, Code(viaGraphQl));
        }
    }

    // ---- the GraphQL fields return what the tools return

    [Theory]
    [MemberData(nameof(GraphQlPageSizes))]
    public async Task GraphQl_ScanModules_ReturnTheSameModulesAsTheTool_PageByPage(int pageSize)
    {
        var (items, _) = await WalkAsync(ListTool, [], McpPaging.MaxLimit);
        var viaGraphQl = new List<JsonNode?>();
        string? cursor = null;
        var calls = 0;
        do
        {
            var after = cursor is null ? string.Empty : $", after: \"{cursor}\"";
            var page = Data(await GraphQlAsync($"{{ scanModules(first: {pageSize}{after}) {{ totalCount pageInfo {{ hasNextPage endCursor }} nodes {{ {SummaryFields} }} }} }}"), "scanModules");
            Assert.Equal(items.Count, page.GetProperty("totalCount").GetInt32());
            viaGraphQl.AddRange(page.GetProperty("nodes").EnumerateArray().Select(node => SummaryOf(node)));
            cursor = page.GetProperty("pageInfo").GetProperty("hasNextPage").GetBoolean() ? page.GetProperty("pageInfo").GetProperty("endCursor").GetString() : null;
            Assert.True(++calls <= items.Count + 1, "the GraphQL cursors never ended");
        }
        while (cursor is not null);

        Assert.Equal(items.Count, viaGraphQl.Count);
        for (var index = 0; index < items.Count; index++)
        {
            AssertSame($"scanModules item {index}", JsonNode.Parse(items[index].GetRawText()), viaGraphQl[index]);
        }
    }

    [Fact]
    public async Task GraphQl_ScanModule_ReturnsTheSameDetailAsTheTool_ForEveryModule()
    {
        foreach (var module in Catalog.Modules)
        {
            var viaTool = JsonNode.Parse((await CallAsync(GetTool, new() { ["scanModuleId"] = module.Id })).GetRawText());

            var viaGraphQl = SummaryOf(Data(await GraphQlAsync($$"""{ scanModule(id: "{{module.Id}}") { {{DetailFields}} } }"""), "scanModule"));

            AssertSame($"the detail of {module.Id}", viaTool, viaGraphQl);
        }
    }

    [Theory]
    [MemberData(nameof(CellTypes))]
    public async Task GraphQl_ScanProfile_ReturnsTheSameProfileAsTheTool_ForEachCellType(string cellType)
    {
        var viaTool = JsonNode.Parse((await CallAsync(ResolveTool, new() { ["cellType"] = cellType })).GetRawText());

        var viaGraphQl = ProfileOf(Data(await GraphQlAsync($$"""{ scanProfile(cellType: "{{cellType}}") { {{ProfileFields}} } }"""), "scanProfile"));

        AssertSame($"the profile of {cellType}", viaTool, viaGraphQl);
    }

    [Theory]
    [MemberData(nameof(Drills))]
    public async Task GraphQl_DrScanCoverage_ReturnsTheSameCoverageAsTheTool_ForEachSeededDrill(string operationId)
    {
        var viaTool = JsonNode.Parse((await CallAsync(CoverageTool, new() { ["operationId"] = operationId })).GetRawText())!["coverage"];

        var viaGraphQl = JsonNode.Parse(Data(await GraphQlAsync($$"""{ drScanCoverage(operationId: "{{operationId}}") { {{CoverageFields}} } }"""), "drScanCoverage").GetRawText());

        AssertSame($"the coverage of {operationId}", viaTool, viaGraphQl);
    }

    // ---- an invalid spec.modules is refused where a manifest is validated, created and sealed

    [Fact]
    public void TheSharedFixtures_AreThere_SoTheManifestTestsBelowHaveSomethingToRunOver()
    {
        Assert.True(ScanReferences.RefusedEverywhere.Count >= 7, $"only {ScanReferences.RefusedEverywhere.Count} shared fixtures are refused in every CELL type");
        Assert.True(ScanReferences.ValidEverywhere.Count >= 8, $"only {ScanReferences.ValidEverywhere.Count} shared fixtures are valid in every CELL type");
        // A refusal is a list of messages from the pipeline, so none of them can be empty.
        Assert.All(ScanReferences.RefusedEverywhere, fixture => Assert.NotEmpty(ScanReferences.ManifestRefusals(fixture)!));
    }

    [Theory]
    [MemberData(nameof(RefusedFixtures))]
    public async Task ManifestValidate_RefusesAnInvalidSpecModules_WithTheMessagesOfThePipeline(string fixture)
    {
        var manifest = await CreateManifestAsync(ScanReferences.ManifestOf(fixture));

        var result = await CallAsync("manifest_validate", new() { ["manifestId"] = manifest.Id });

        Assert.False(result.GetProperty("isValid").GetBoolean());
        Assert.Equal(Refusals(fixture), result.GetProperty("errors").EnumerateArray().Select(error => ScanReferences.RuleFree(error.GetString()!)));
    }

    [Theory]
    [MemberData(nameof(RefusedFixtures))]
    public async Task ManifestCreate_StoresAnInvalidSpecModulesManifestAsInvalid_WithTheMessagesOfThePipeline(string fixture)
    {
        var yaml = ScanReferences.ManifestOf(fixture);

        // CreateAsync is what the GraphQL mutation createManifest calls; there is no manifest_create MCP tool.
        var created = await Manifests.CreateAsync("cust-contoso", $"Invalid {fixture}", yaml, Ct);
        var viaGraphQl = Data(await GraphQlAsync(
            "mutation($customer: String!, $name: String!, $yaml: String!) { createManifest(customerId: $customer, name: $name, yamlContent: $yaml) { id isValid validationError } }",
            new() { ["customer"] = "cust-contoso", ["name"] = $"Invalid {fixture} through GraphQL", ["yaml"] = yaml }), "createManifest");

        Assert.False(created.IsValid);
        Assert.False(viaGraphQl.GetProperty("isValid").GetBoolean());
        Assert.Equal(Refusals(fixture), ScanReferences.RuleFreeMessages(created.ValidationError!));
        Assert.Equal(Refusals(fixture), ScanReferences.RuleFreeMessages(Text(viaGraphQl, "validationError")));
    }

    [Theory]
    [MemberData(nameof(RefusedFixtures))]
    public async Task Publish_RefusesAnInvalidSpecModulesManifest_WithTheMessagesOfThePipeline_AndSealsNothing(string fixture)
    {
        var manifest = await CreateManifestAsync(ScanReferences.ManifestOf(fixture));

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => Manifests.PublishAsync(manifest.Id, Ct));
        var viaGraphQl = SingleError(await GraphQlAsync($$"""mutation { publishManifest(manifestId: "{{manifest.Id}}") { id isSealed } }"""));

        var prefix = $"Manifest '{manifest.Id}' is not valid; refusing to seal. Errors: ";
        Assert.StartsWith(prefix, refusal.Message, StringComparison.Ordinal);
        Assert.Equal(Refusals(fixture), ScanReferences.RuleFreeMessages(refusal.Message[prefix.Length..]));
        Assert.Equal("BUSINESS_RULE", Code(viaGraphQl));
        Assert.Equal(refusal.Message, Message(viaGraphQl));
        Assert.False((await Manifests.GetByIdAsync(manifest.Id, Ct))!.IsSealed);
    }

    [Theory]
    [MemberData(nameof(ValidFixtures))]
    public async Task AValidSpecModules_IsValidWhereAManifestIsValidatedAndCreated_AndSealsWhenPublished(string fixture)
    {
        var manifest = await CreateManifestAsync(ScanReferences.ManifestOf(fixture));

        var result = await CallAsync("manifest_validate", new() { ["manifestId"] = manifest.Id });
        var sealedManifest = await Manifests.PublishAsync(manifest.Id, Ct);

        Assert.True(manifest.IsValid);
        Assert.Null(manifest.ValidationError);
        Assert.True(result.GetProperty("isValid").GetBoolean());
        Assert.Empty(result.GetProperty("errors").EnumerateArray());
        Assert.True(sealedManifest.IsSealed);
    }

    public static TheoryData<string, string, string[]> DemoShapes => new()
    {
        { ManifestDraft.StarterYaml, "the starter text of the Designer", [] },
        { "recovery:\n  mode: basic\n  regions: [primary]\n  vms: standard\n  retention: 30d", "the basic template", [] },
        { "junk: true", "no recovery section at all", [MissingRecovery, MissingMode] },
        { "recovery:\n  regions: [primary]", "a recovery section without a mode", [MissingMode] },
        { "mode: basic", "a mode without a recovery section", [MissingRecovery] },
        { ManifestDraft.StarterYaml + "\nspec:\n  name: nothing-to-see", "a spec section that has no modules", [] },
        { ManifestDraft.StarterYaml + "\nspec:\n  modules:\n    cell-networking:\n      enabled: true\n    partner-scan:\n      partner: demo", "modules that are not scan modules", [] },
    };

    [Theory]
    [MemberData(nameof(DemoShapes))]
    public async Task AManifestInTheDemoRecoveryShape_StillValidatesWithTheSameMessagesAsBefore(string yaml, string what, string[] errors)
    {
        var valid = errors.Length == 0;
        var manifest = await CreateManifestAsync(yaml);

        var result = await CallAsync("manifest_validate", new() { ["manifestId"] = manifest.Id });

        Assert.True(valid == manifest.IsValid, $"{what}: stored as {(manifest.IsValid ? "valid" : "invalid")}");
        Assert.Equal(valid ? null : string.Join("; ", errors), manifest.ValidationError);
        Assert.Equal(valid, result.GetProperty("isValid").GetBoolean());
        Assert.Equal(errors, result.GetProperty("errors").EnumerateArray().Select(error => error.GetString()));
    }

    [Fact]
    public async Task ADemoManifest_MadeFromATemplate_ValidatesAsItAlwaysDid()
    {
        foreach (var template in (await Manifests.ListTemplatesAsync(Ct)).Select(template => template.Id))
        {
            var manifest = await Manifests.CreateFromTemplateAsync(template, "cust-contoso", Ct);

            var result = await CallAsync("manifest_validate", new() { ["manifestId"] = manifest.Id });

            Assert.True(manifest.IsValid, template);
            Assert.True(result.GetProperty("isValid").GetBoolean(), template);
            Assert.Empty(result.GetProperty("errors").EnumerateArray());
        }
    }

    [Theory]
    [MemberData(nameof(CellTypes))]
    public async Task TheSnippetOfTheDesigner_IsAValidManifestThroughTheHost_AndResolvesToTheProfileThePanelShows(string cellType)
    {
        var defaults = Catalog.ResolveProfile(cellType);
        // The change an operator makes in the panel: the first two modules switched the other way.
        var overrides = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        foreach (var entry in defaults.Entries.Take(2))
        {
            overrides[entry.Id] = JsonSerializer.SerializeToElement(new { enabled = !entry.Enabled });
        }

        var shown = Catalog.ResolveProfile(cellType, overrides);
        var snippet = ScanOverrideSnippet.Build(defaults, shown);
        var manifest = await CreateManifestAsync("recovery:\n  mode: basic\n" + snippet);

        var validated = await CallAsync("manifest_validate", new() { ["manifestId"] = manifest.Id });
        var resolved = await CallAsync(ResolveTool, new() { ["cellType"] = cellType, ["manifestId"] = manifest.Id });

        Assert.True(manifest.IsValid, manifest.ValidationError);
        Assert.True(validated.GetProperty("isValid").GetBoolean());
        Assert.Contains("spec:", snippet, StringComparison.Ordinal);
        AssertSame($"the profile of the snippet in {cellType}", ToNode(shown), JsonNode.Parse(resolved.GetRawText()));
    }

    // ---- nothing here writes

    [Fact]
    public async Task EveryScanTool_AndEveryScanField_LeavesWhatTheServicesStoreAsItWas()
    {
        var manifest = await CreateManifestAsync(ScanReferences.ManifestOf("valid-disable-recommended"));
        var before = await SnapshotAsync(manifest.Id);

        foreach (var cellType in ScanCellTypes.All)
        {
            await CallAsync(ResolveTool, new() { ["cellType"] = cellType });
            await CallAsync(ResolveTool, new() { ["cellType"] = cellType, ["manifestId"] = manifest.Id });
            await GraphQlAsync($$"""{ scanProfile(cellType: "{{cellType}}", manifestId: "{{manifest.Id}}") { cellType } }""");
        }

        await WalkAsync(ListTool, [], limit: 5);
        await CallAsync(GetTool, new() { ["scanModuleId"] = Catalog.Modules[0].Id });
        await GraphQlAsync($$"""{ scanModule(id: "{{Catalog.Modules[0].Id}}") { id } scanModules(first: 3) { nodes { id } } }""");
        foreach (var drill in SeededDrills)
        {
            await CallAsync(CoverageTool, new() { ["operationId"] = drill.Id });
            await GraphQlAsync($$"""{ drScanCoverage(operationId: "{{drill.Id}}") { overall } }""");
        }

        Assert.Equal(before, await SnapshotAsync(manifest.Id));
    }

    // ---- one rule, declared once

    // What a module id is, written from the rule: lowercase letters, digits and hyphens, from 1 to 64
    // characters, the first a letter or a digit. It is not read from the code: it is what both consumers must agree with. The two ids at
    // the end of each group are the edges: the longest and the shortest that pass, the first that does not.
    private static readonly (string Id, bool Valid)[] ModuleIdRule =
    [
        ("a", true), ("0", true), ("x-ray", true), ("9-lives", true), ("ends-with-hyphen-", true), (new string('a', 64), true),
        (string.Empty, false), ("-leading-hyphen", false), ("Upper", false), ("under_score", false), ("dot.ted", false), ("with space", false),
        (new string('a', 65), false), ("line-feed\n", false), ("caf\u00e9", false), ("\u0663", false), ("\uff41", false), ("zero\u200bwidth", false),
    ];

    [Fact]
    public void TheModuleIdRule_IsOneRule_TheCoverageMapperAndTheDescriptorReaderAcceptAndRefuseTheSameIds()
    {
        // The module ID rule has one declaration, which the mapper of the results and the reader of the
        // descriptors both use, so a coverage row and a descriptor cannot disagree about what a module is. A source scan of the
        // repository (EndToEnd.Tests.ps1) proves there is one declaration and that both consumers use it; this proves what it says,
        // as written, and through both consumers, and that every module of the catalog is one it accepts.
        Assert.Equal((@"^[a-z0-9][a-z0-9-]{0,63}\z", RegexOptions.CultureInvariant), (ScanTokens.Pattern().ToString(), ScanTokens.Pattern().Options));
        Assert.All(Catalog.Modules, module => Assert.Matches(ScanTokens.Pattern(), module.Id));

        var folder = Path.Combine(Path.GetTempPath(), "scan-e2e-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            foreach (var (id, valid) in ModuleIdRule)
            {
                var shown = JsonSerializer.Serialize(id);
                Assert.True(valid == MapperAccepts(id), $"the coverage mapper {(valid ? "refuses" : "accepts")} the module id {shown}");
                Assert.True(valid == ReaderAccepts(folder, id), $"the descriptor reader {(valid ? "refuses" : "accepts")} the module id {shown}");
            }
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    // ---- helpers

    // Whether the mapper of the results takes the id as the id of a module: a result of a seeded drill whose first module has it.
    private static bool MapperAccepts(string id)
    {
        var stage4 = JsonNode.Parse(DemoScanSamples.Stage4("op-001"))!;
        stage4["engines"]![0]!["engine"]!["id"] = id;
        try
        {
            var coverage = ScanCoverageMapper.FromArtifacts(stage4.ToJsonString(), DemoScanSamples.Stage6("op-001"), "op-001");

            return coverage!.Modules.Any(module => module.Id == id);
        }
        catch (ArgumentException exception)
        {
            Assert.Contains("engines[0].engine.id must be a module id", exception.Message, StringComparison.Ordinal);
            return false;
        }
    }

    // Whether the reader of the descriptors takes the id as the id of a module: a descriptor of the source of truth with it, in a folder of its own.
    private static bool ReaderAccepts(string folder, string id)
    {
        var descriptor = JsonNode.Parse(ScanReferences.Descriptors[0].GetRawText())!;
        descriptor["id"] = id;
        // The reader insists that a descriptor is named for its id, so it is when the id can name a file at all.
        var name = id.Length > 0 && id.All(character => char.IsAsciiLetterLower(character) || char.IsAsciiDigit(character) || character == '-') ? id : "refused";
        var path = Path.Combine(folder, name + ".json");
        File.WriteAllText(path, descriptor.ToJsonString());
        try
        {
            return ScanDescriptorReader.ReadAll(folder).Single().Id == id;
        }
        catch (InvalidOperationException exception)
        {
            Assert.Contains("id must be", exception.Message, StringComparison.Ordinal);
            return false;
        }
        finally
        {
            File.Delete(path);
        }
    }

    // Every tool the app declares, by the name of its attribute: the population platform_capabilities counts.
    private static List<string> DeclaredToolNames() =>
        [.. typeof(ScanCoverageMapper).Assembly.GetTypes()
            .SelectMany(type => type.GetMethods(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance))
            .Select(method => method.GetCustomAttribute<McpServerToolAttribute>()?.Name)
            .OfType<string>()];

    // What the control plane would have to say for the refusals of a fixture, from the pipeline's own words.
    private static string[] Refusals(string fixture) =>
        [.. ScanReferences.ManifestRefusals(fixture)!.Select(ScanReferences.RuleFree)];

    private static void AssertResolution(string where, JsonElement expected, JsonElement actual)
    {
        Assert.Equal(expected.GetProperty("source").GetString(), Text(actual, "source"));
        Assert.Equal(expected.GetProperty("passThroughKeys").EnumerateArray().Select(key => key.GetString()), actual.GetProperty("passThroughKeys").EnumerateArray().Select(key => key.GetString()));
        Assert.Equal(expected.GetProperty("warnings").EnumerateArray().Select(warning => warning.GetString()), actual.GetProperty("warnings").EnumerateArray().Select(warning => warning.GetString()));
        var wanted = expected.GetProperty("entries").EnumerateArray().ToList();
        var got = actual.GetProperty("entries").EnumerateArray().ToList();
        Assert.Equal(wanted.Select(Id), got.Select(Id));
        for (var index = 0; index < wanted.Count; index++)
        {
            Assert.Equal(
                (Id(wanted[index]), wanted[index].GetProperty("enabled").GetBoolean(), Text(wanted[index], "mode"), wanted[index].GetProperty("required").GetBoolean(), Text(wanted[index], "source")),
                (Id(got[index]), got[index].GetProperty("enabled").GetBoolean(), Text(got[index], "mode"), got[index].GetProperty("required").GetBoolean(), Text(got[index], "source")));
            Assert.True(ScanReferences.JsonEqual(wanted[index].GetProperty("options"), got[index].GetProperty("options")), $"{where}: the options of {Id(wanted[index])} differ");
        }
    }

    private static string Id(JsonElement item) => item.GetProperty("id").GetString()!;

    private static string Text(JsonElement item, string property) => item.GetProperty(property).GetString()!;

    private static string Describe(McpClientTool tool, string parameter) =>
        tool.ProtocolTool.InputSchema.GetProperty("properties").GetProperty(parameter).GetProperty("description").GetString()!;

    private static string Text(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));

    // What the MCP endpoint sends for a value: the options the SDK serializes a tool's answer with.
    private static JsonNode? ToNode<T>(T value) => JsonSerializer.SerializeToNode(value, McpJsonUtilities.DefaultOptions);

    // The same JSON without its null members: the MCP serializer leaves a null out and GraphQL spells it null, and neither is a difference.
    private static JsonNode? WithoutNulls(JsonNode? node) => node switch
    {
        JsonObject members => new JsonObject(members.Where(member => member.Value is not null).Select(member => KeyValuePair.Create(member.Key, WithoutNulls(member.Value)))),
        JsonArray items => new JsonArray([.. items.Select(WithoutNulls)]),
        _ => node?.DeepClone(),
    };

    private static void AssertSame(string what, JsonNode? expected, JsonNode? actual) =>
        Assert.True(
            JsonNode.DeepEquals(WithoutNulls(expected), WithoutNulls(actual)),
            $"{what} differs.{Environment.NewLine}expected: {WithoutNulls(expected)?.ToJsonString()}{Environment.NewLine}actual:   {WithoutNulls(actual)?.ToJsonString()}");

    // A GraphQL list of { key, value } pairs is the dictionary that the tools answer with.
    private static JsonObject FromPairs(JsonNode? pairs) =>
        new(pairs!.AsArray().Select(pair => KeyValuePair.Create(pair!["key"]!.GetValue<string>(), pair["value"]?.DeepClone())));

    // A module as GraphQL answers with it, in the shape of the tools' answer.
    private static JsonObject SummaryOf(JsonElement node)
    {
        var module = JsonNode.Parse(node.GetRawText())!.AsObject();
        module["defaults"] = FromPairs(module["defaults"]);
        return module;
    }

    // A profile as GraphQL answers with it, in the shape of the tools' answer.
    private static JsonObject ProfileOf(JsonElement node)
    {
        var profile = JsonNode.Parse(node.GetRawText())!.AsObject();
        foreach (var entry in profile["entries"]!.AsArray())
        {
            entry!["options"] = FromPairs(entry["options"]);
        }

        return profile;
    }

    private async Task<Manifest> CreateManifestAsync(string yaml) =>
        await Manifests.CreateAsync("cust-contoso", $"End to end {Guid.NewGuid():N}", yaml, Ct);

    // What the scan surfaces could plausibly write to, read back through the services' own interfaces.
    private async Task<string> SnapshotAsync(string manifestId)
    {
        var services = host.Services;
        var state = new
        {
            operations = await DrService.ListAllAsync(ct: Ct),
            cells = await services.GetRequiredService<ICellService>().ListAsync(ct: Ct),
            customers = await services.GetRequiredService<ICustomerService>().ListAsync(Ct),
            plugins = await services.GetRequiredService<IPluginService>().ListAsync(ct: Ct),
            sessions = await services.GetRequiredService<IRecoveryService>().ListAllAsync(Ct),
            catalog = Catalog.Modules,
            manifest = await Manifests.GetByIdAsync(manifestId, Ct),
        };
        return JsonSerializer.Serialize(state);
    }

    private async Task<JsonElement> CallAsync(string tool, Dictionary<string, object?>? arguments = null)
    {
        var response = await host.Client.CallToolAsync(tool, arguments ?? [], cancellationToken: Ct);

        Assert.True(response.IsError != true, $"{tool} failed: {Text(response)}");
        using var document = JsonDocument.Parse(Text(response));
        return document.RootElement.Clone();
    }

    private async Task<string> CallFailingAsync(string tool, Dictionary<string, object?> arguments)
    {
        var response = await host.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);

        Assert.True(response.IsError, $"{tool} should have failed, and answered: {Text(response)}");
        return Text(response);
    }

    private async Task<(List<JsonElement> Items, List<JsonElement> Pages)> WalkAsync(string tool, Dictionary<string, object?> arguments, int limit)
    {
        var items = new List<JsonElement>();
        var pages = new List<JsonElement>();
        string? cursor = null;
        for (var calls = 0; calls < 1_000; calls++)
        {
            var call = new Dictionary<string, object?>(arguments) { ["limit"] = limit };
            if (cursor is not null)
            {
                call["cursor"] = cursor;
            }

            var page = await CallAsync(tool, call);
            pages.Add(page);
            items.AddRange(page.GetProperty("items").EnumerateArray());
            if (!page.GetProperty("hasMore").GetBoolean())
            {
                Assert.False(page.TryGetProperty("nextCursor", out _), "the last page offers no cursor");
                return (items, pages);
            }

            cursor = page.GetProperty("nextCursor").GetString();
        }

        throw new InvalidOperationException($"The cursors of {tool} never ended.");
    }

    private async Task<JsonElement> GraphQlAsync(string query, Dictionary<string, object?>? variables = null)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query, variables }), Encoding.UTF8, "application/json");
        using var response = await host.Http.PostAsync("/graphql", content, Ct);
        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        return document.RootElement.Clone();
    }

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
}

/// <summary>
/// The two portal views of the scan surfaces, rendered by bUnit with the real services of the real host (the seeded demo scenario and
/// the real catalog) instead of the doubles of the page tests: the Manifest Designer shows the profile that the tools resolve, and
/// DR Reports opens the coverage blade, which shows what <c>dr_scan_coverage</c> says. Nothing the views do changes what is stored.
/// </summary>
public sealed class ScanSurfaceEndToEndPagesTests : BladeTestBase, IClassFixture<ScanSurfaceHost>
{
    // The panel's columns, in order.
    private const int SourceColumn = 5;
    private const int WillRunColumn = 6;

    private const string ResolveToolName = "scan_profile_resolve";

    private readonly ScanSurfaceHost _host;

    public ScanSurfaceEndToEndPagesTests(ScanSurfaceHost host)
    {
        _host = host;
        // The portal reads what the host serves: the same singletons, so what a page shows is what the tools and the fields serve.
        Services.AddSingleton(Real<ICellService>());
        Services.AddSingleton(Real<ICustomerService>());
        Services.AddSingleton(Real<IDrValidationService>());
        Services.AddSingleton(Real<IPluginService>());
        Services.AddSingleton(Real<IRecoveryService>());
        Services.AddSingleton(Real<IManifestService>());
        Services.AddSingleton(Real<IInfrastructureDiscoveryService>());
        Services.AddSingleton(Real<IAgentCatalogService>());
        Services.AddSingleton(Real<IMemoryExplorerService>());
        Services.AddSingleton(Real<IScanCatalogService>());
    }

    public static TheoryData<string> Drills => ["op-001", "op-003", "op-004"];

    private IScanCatalogService Catalog => Real<IScanCatalogService>();

    private IDrValidationService DrService => Real<IDrValidationService>();

    // ---- the Manifest Designer

    [Fact]
    public void TheManifestDesigner_RendersWithTheDemoData_AndShowsOneRowForEveryModuleOfTheCatalog_WhichSaysItChangesNothing()
    {
        var cut = Render<ManifestDesigner>();

        var ids = Catalog.Modules.Select(module => module.Id).ToList();
        cut.WaitForAssertion(() => Assert.Equal(ids.Count, cut.FindAll("tbody tr").Count), DispatcherWait);
        Assert.Equal(ids.Select(id => $"Enabled for {id}"), cut.FindComponents<FluentSwitch>().Select(candidate => LabelOf(candidate.Instance.AdditionalAttributes)).Where(name => name.StartsWith("Enabled for ", StringComparison.Ordinal)));
        var text = Words(string.Concat(cut.Nodes.Select(node => node.TextContent)));
        Assert.DoesNotContain("Couldn't load", text, StringComparison.Ordinal);
        Assert.Contains("Nothing here changes the manifest.", text, StringComparison.Ordinal);
        Assert.Contains("Prerequisites are checked when a drill runs, not here", text, StringComparison.Ordinal);
        Assert.Null(cut.FindComponent<ScanModulesPanel>().Instance.ManifestId);
    }

    [Fact]
    public async Task TheManifestDesigner_ShowsTheProfileThatTheToolResolves_ForTheManifestThatIsOpen()
    {
        var module = Catalog.Modules[0];
        var other = Catalog.Modules[1];
        // The module is switched the other way from its default; the other one is switched off.
        var switched = Catalog.ResolveProfile(ScanCellTypes.ValidationTwin).Entries[0].Enabled ? "false" : "true";
        var manifest = await Real<IManifestService>().CreateAsync(
            "cust-contoso",
            $"Designer {Guid.NewGuid():N}",
            $"recovery:\n  mode: basic\nspec:\n  modules:\n    {module.Id}:\n      enabled: {switched}\n    {other.Id}:\n      enabled: false\n",
            Ct);
        var navigation = Services.GetRequiredService<NavigationManager>();
        navigation.NavigateTo(navigation.GetUriWithQueryParameter("id", manifest.Id));

        var cut = Render<ManifestDesigner>();

        // A manifest is opened for the CELL type that the panel starts with.
        var viaTool = await ResolveThroughToolAsync(ScanCellTypes.ValidationTwin, manifest.Id);
        cut.WaitForAssertion(() => Assert.Equal(manifest.Id, cut.FindComponent<ScanModulesPanel>().Instance.ManifestId), DispatcherWait);
        cut.WaitForAssertion(() => Assert.Equal("override", CellOf(cut, module.Id, SourceColumn)), DispatcherWait);
        Assert.Equal(viaTool.Count, cut.FindAll("tbody tr").Count);
        foreach (var entry in viaTool)
        {
            var id = entry["id"]!.GetValue<string>();
            Assert.Equal(
                (entry["enabled"]!.GetValue<bool>(), entry["mode"]!.GetValue<string>(), entry["required"]!.GetValue<bool>(), entry["source"]!.GetValue<string>()),
                (SwitchOf(cut, $"Enabled for {id}").Instance.Value, SelectOf(cut, $"Mode for {id}").Instance.Value, SwitchOf(cut, $"Required for {id}").Instance.Value, CellOf(cut, id, SourceColumn)));
            var willRun = CellOf(cut, id, WillRunColumn);
            // The words of the cell are worked out from the descriptor file, which neither the tool nor the page reads for this.
            var declared = ScanSourceCatalog.DeclaresScript(ScanReferences.Descriptors.Single(descriptor => descriptor.GetProperty("id").GetString() == id));
            Assert.Equal(!entry["enabled"]!.GetValue<bool>() ? "No: Switched off" : declared ? "Yes" : "No: Not implemented yet", willRun);
            Assert.Equal(entry["willRun"]!.GetValue<bool>(), willRun.StartsWith("Yes", StringComparison.Ordinal));
            if (entry["skipReason"] is { } reason)
            {
                Assert.EndsWith(reason.GetValue<string>() switch { "disabled" => "Switched off", "not-implemented" => "Not implemented yet", var token => token }, willRun, StringComparison.Ordinal);
            }
        }
    }

    // ---- DR Reports and the coverage blade

    [Fact]
    public async Task DrReports_ListsTheSeededDrills_EachWithAScanCoverageButtonNamedForItsDrill()
    {
        var scored = (await DrService.ListAllAsync("dr-validation", Ct)).Where(drill => drill.ConfidenceResult is not null).Select(drill => drill.Id).Order(StringComparer.Ordinal).ToList();
        Assert.Contains("op-001", scored);

        var page = RenderPage(scored.Count);

        Assert.Equal(scored.Select(id => $"View scan coverage for drill {id}"), Openers(page).Select(NameOf).Order(StringComparer.Ordinal));
        Assert.Contains(page.FindAll("thead th"), header => Words(header.TextContent) == "Scan coverage");
        Assert.DoesNotContain("Error loading DR reports", Words(page.Markup), StringComparison.Ordinal);
    }

    [Theory]
    [MemberData(nameof(Drills))]
    public async Task TheCoverageBlade_OpensFromDrReportsForASeededDrill_AndShowsWhatTheToolReports(string operationId)
    {
        var scored = (await DrService.ListAllAsync("dr-validation", Ct)).Count(drill => drill.ConfidenceResult is not null);
        var host = Render<BladeHost>();
        var page = RenderPage(scored);
        var coverage = await CoverageThroughToolAsync(operationId);

        Assert.Single(Openers(page), button => NameOf(button) == $"View scan coverage for drill {operationId}");
        Openers(page).Single(button => NameOf(button) == $"View scan coverage for drill {operationId}").Click();

        var entry = Assert.Single(Blades.Stack);
        Assert.Equal(typeof(ScanCoverageBlade), entry.BladeType);
        Assert.Equal(operationId, entry.Parameters["OperationId"]);
        var modules = coverage["modules"]!.AsArray().Select(row => row!).ToList();
        host.WaitForAssertion(() => Assert.Equal(modules.Count, host.FindAll("tbody tr.fluent-data-grid-row").Count), DispatcherWait);
        Assert.Contains($"Drill {operationId}", Words(host.Find(".forge-blade-title-block").TextContent), StringComparison.Ordinal);
        var summary = SummaryOf(host);
        Assert.Equal(coverage["overall"]!.GetValue<string>(), summary["Overall result"].Split(' ')[0], ignoreCase: true);
        Assert.Equal(coverage["cellType"]!.GetValue<string>(), summary["CELL type"]);
        Assert.StartsWith(coverage["securityHealth"]!.GetValue<double>().ToString(CultureInfo.InvariantCulture), summary["Security health"], StringComparison.Ordinal);
        // The grid shows the modules the tool lists, problems first: the same set, each with the mode, the state and the share the tool gives.
        var rows = host.FindAll("tbody tr.fluent-data-grid-row").Select(row => row.QuerySelectorAll("td").Select(cell => Words(cell.TextContent)).ToArray()).ToList();
        Assert.Equal(modules.Select(row => row["id"]!.GetValue<string>()).Order(StringComparer.Ordinal), rows.Select(row => row[0]).Order(StringComparer.Ordinal));
        foreach (var module in modules)
        {
            var row = rows.Single(candidate => candidate[0] == module["id"]!.GetValue<string>());
            Assert.Equal(module["mode"]!.GetValue<string>(), row[1]);
            Assert.Equal(module["state"]!.GetValue<string>().Replace('-', ' '), row[3], ignoreCase: true);
            Assert.StartsWith(module["fraction"]!.GetValue<double>().ToString(CultureInfo.InvariantCulture), row[4], StringComparison.Ordinal);
        }
    }

    [Fact]
    public async Task TheCoverageBlade_OfADrillWithoutCoverage_SaysSo_AndOfADrillThatHasNotSucceeded_ShowsTheRefusalOfTheServiceInItsWords()
    {
        var all = await DrService.ListAllAsync(ct: Ct);
        var without = all.First(drill => drill.Status == OperationStatus.Succeeded && drill.ScanCoverage is null);
        var failed = all.First(drill => drill.Status == OperationStatus.Failed);
        var refusal = await RefusalOfAsync(failed.Id);

        var empty = await OpenAsync<ScanCoverageBlade>(new { OperationId = without.Id });

        empty.WaitForAssertion(() => Assert.Contains("This drill ran before scan coverage was recorded.", Words(empty.Markup), StringComparison.Ordinal), DispatcherWait);
        Assert.Empty(empty.FindAll("table"));

        await Blades.PopAllAsync();
        var refused = await OpenAsync<ScanCoverageBlade>(new { OperationId = failed.Id });

        refused.WaitForAssertion(() => Assert.Contains(refusal, Words(string.Concat(refused.Nodes.Select(node => node.TextContent))), StringComparison.Ordinal), DispatcherWait);
        Assert.Empty(refused.FindAll("table"));
    }

    [Fact]
    public async Task RenderingThePages_AndOpeningTheBlade_ChangesNothingTheServicesStore()
    {
        var before = await SnapshotAsync();
        var scored = (await DrService.ListAllAsync("dr-validation", Ct)).Count(drill => drill.ConfidenceResult is not null);
        var host = Render<BladeHost>();
        var page = RenderPage(scored);
        Openers(page).First().Click();
        host.WaitForAssertion(() => Assert.NotEmpty(host.FindAll("tbody tr.fluent-data-grid-row")), DispatcherWait);
        var designer = Render<ManifestDesigner>();
        designer.WaitForAssertion(() => Assert.Equal(Catalog.Modules.Count, designer.FindAll("tbody tr").Count), DispatcherWait);

        Assert.Equal(before, await SnapshotAsync());
    }

    // ---- helpers

    private T Real<T>() where T : notnull => _host.Services.GetRequiredService<T>();

    private IRenderedComponent<DrReports> RenderPage(int drills)
    {
        // The page's metric tooltips need the provider that MainLayout renders in the app.
        Render<FluentTooltipProvider>();
        var page = Render<DrReports>();
        // The page lists the recovery sessions in a second grid, so the drills are counted by their buttons, one in each row.
        page.WaitForAssertion(() => Assert.Equal(drills, Openers(page).Length), DispatcherWait);
        return page;
    }

    private static IElement[] Openers(IRenderedComponent<DrReports> page) =>
        [.. page.FindAll("fluent-button").Where(button => (button.GetAttribute("aria-label") ?? string.Empty).StartsWith("View scan coverage for drill ", StringComparison.Ordinal))];

    private static IRenderedComponent<FluentSwitch> SwitchOf(IRenderedComponent<IComponent> cut, string name) =>
        cut.FindComponents<FluentSwitch>().Single(candidate => LabelOf(candidate.Instance.AdditionalAttributes) == name);

    private static IRenderedComponent<FluentSelect<string, string>> SelectOf(IRenderedComponent<IComponent> cut, string name) =>
        cut.FindComponents<FluentSelect<string, string>>().Single(candidate => LabelOf(candidate.Instance.AdditionalAttributes) == name);

    // The accessible name a component was given.
    private static string LabelOf(IReadOnlyDictionary<string, object>? attributes) =>
        attributes is not null && attributes.TryGetValue("aria-label", out var label) ? label?.ToString() ?? string.Empty : string.Empty;

    // The accessible name of a rendered control: its label, or else its text.
    private static string NameOf(IElement control)
    {
        var label = control.GetAttribute("aria-label");
        return string.IsNullOrWhiteSpace(label) ? Words(control.TextContent) : Words(label);
    }

    private static IElement RowOf(IRenderedComponent<IComponent> cut, string id) =>
        cut.FindAll("tbody tr").Single(row => row.QuerySelector($"fluent-switch[aria-label='Enabled for {id}']") is not null);

    private static string CellOf(IRenderedComponent<IComponent> cut, string id, int column) =>
        Words(RowOf(cut, id).QuerySelectorAll("td")[column].TextContent);

    // The label and the value of each line of the summary above the grid.
    private static Dictionary<string, string> SummaryOf(IRenderedComponent<BladeHost> host) =>
        host.FindAll(".forge-detail-row").ToDictionary(
            row => Words(row.QuerySelector(".forge-detail-row__label")!.TextContent),
            row => Words(row.QuerySelector(".forge-detail-row__value")!.TextContent),
            StringComparer.Ordinal);

    // The text of an element as a reader sees it: one space between words, none at the ends.
    private static string Words(string? text) =>
        string.Join(' ', (text ?? string.Empty).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    private async Task<List<JsonNode>> ResolveThroughToolAsync(string cellType, string manifestId)
    {
        var reply = await _host.Client.CallToolAsync(ResolveToolName, new Dictionary<string, object?> { ["cellType"] = cellType, ["manifestId"] = manifestId }, cancellationToken: Ct);

        Assert.True(reply.IsError != true, "scan_profile_resolve failed");
        return [.. JsonNode.Parse(Joined(reply))!["entries"]!.AsArray().Select(entry => entry!)];
    }

    private async Task<JsonNode> CoverageThroughToolAsync(string operationId)
    {
        var reply = await _host.Client.CallToolAsync("dr_scan_coverage", new Dictionary<string, object?> { ["operationId"] = operationId }, cancellationToken: Ct);

        Assert.True(reply.IsError != true, "dr_scan_coverage failed");
        return JsonNode.Parse(Joined(reply))!["coverage"]!;
    }

    // The words of the refusal that the tool gives, without its code.
    private async Task<string> RefusalOfAsync(string operationId)
    {
        var reply = await _host.Client.CallToolAsync("dr_scan_coverage", new Dictionary<string, object?> { ["operationId"] = operationId }, cancellationToken: Ct);

        Assert.True(reply.IsError, "a drill that has not succeeded should be refused");
        const string code = "BUSINESS_RULE: ";
        var text = Joined(reply);
        Assert.StartsWith(code, text, StringComparison.Ordinal);
        return text[code.Length..];
    }

    private static string Joined(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));

    private async Task<string> SnapshotAsync()
    {
        var state = new
        {
            operations = await DrService.ListAllAsync(ct: Ct),
            cells = await Real<ICellService>().ListAsync(ct: Ct),
            customers = await Real<ICustomerService>().ListAsync(Ct),
            plugins = await Real<IPluginService>().ListAsync(ct: Ct),
            sessions = await Real<IRecoveryService>().ListAllAsync(Ct),
            catalog = Catalog.Modules,
        };
        return System.Text.Json.JsonSerializer.Serialize(state);
    }

    private static CancellationToken Ct => Xunit.TestContext.Current.CancellationToken;
}
