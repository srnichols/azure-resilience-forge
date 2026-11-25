using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Mcp.Tools;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Forge.ControlPlane.Tests.Services;
using Microsoft.AspNetCore.Authorization;
using Microsoft.Extensions.DependencyInjection;
using ModelContextProtocol;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// The scan tools, through the real MCP endpoint of one demo host: the three
/// <c>scan_*</c> tools of the catalog and <c>dr_scan_coverage</c>. Each reads and nothing more, answers a page or one bounded
/// record, says what it looked up when there is nothing to show, and refuses what it can't use with a code and a message that
/// does not carry the caller's text unchecked. Every expectation about the data is read from the services at run time, so a
/// descriptor that changes its status or a seed that gains a drill does not need an edit here.
/// </summary>
public sealed partial class ScanToolsTests(McpErrorContractTests.DemoHost demo) : IClassFixture<McpErrorContractTests.DemoHost>
{
    private const string ListTool = "scan_module_list";
    private const string GetTool = "scan_module_get";
    private const string ResolveTool = "scan_profile_resolve";
    private const string CoverageTool = "dr_scan_coverage";

    private const string AnotherSearch = "VALIDATION: cursor belongs to a different search. Leave cursor out to start again with these filters.";

    private const string Recovery = "recovery:\n  mode: basic\n  regions: [primary]\n";

    // What an answer about one thing may weigh before it is an unbounded surface (the architecture guardrails flag about 10 KB of
    // JSON that cannot be asked for in smaller pieces); a page is bounded by its limit, so a list is held to a size for each item.
    private const int MaxAnswerBytes = 10 * 1024;
    private const int MaxListItemBytes = 2 * 1024;

    private static readonly string[] ScanToolNames = [ListTool, GetTool, ResolveTool, CoverageTool];

    // The drills the default scenario seeds: with scan coverage, without it, and before they have succeeded.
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

    private IScanCatalogService Catalog => demo.Services.GetRequiredService<IScanCatalogService>();

    // ---- what the server lists

    [Fact]
    public async Task TheFourScanTools_AreListed_EachOneReadOnly_AndTheScanDomainHoldsExactlyThree()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(tool => tool.Name, StringComparer.Ordinal);

        Assert.All(ScanToolNames, name => Assert.True(tools.ContainsKey(name), $"{name} is not listed"));
        Assert.All(ScanToolNames, name => Assert.True(tools[name].ProtocolTool.Annotations?.ReadOnlyHint, $"{name} must be marked read-only"));
        // dr_scan_coverage belongs to the dr domain, by the text before its first underscore.
        Assert.Equal([GetTool, ListTool, ResolveTool], tools.Keys.Where(name => name.StartsWith("scan_", StringComparison.Ordinal)).Order(StringComparer.Ordinal));
    }

    [Fact]
    public async Task PlatformCapabilities_CountsTheScanDomain_AndTheNewDrTool_FromWhatIsRegistered()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).Select(tool => tool.Name).ToList();

        var capabilities = await CallAsync("platform_capabilities", []);

        var domains = capabilities.GetProperty("toolDomains").EnumerateArray().ToDictionary(domain => domain.GetProperty("domain").GetString()!, StringComparer.Ordinal);
        Assert.Equal(tools.Count, capabilities.GetProperty("totalTools").GetInt32());
        Assert.Equal(tools.Count(name => name.StartsWith("scan_", StringComparison.Ordinal)), domains["scan"].GetProperty("toolCount").GetInt32());
        Assert.Equal(tools.Count(name => name.StartsWith("dr_", StringComparison.Ordinal)), domains["dr"].GetProperty("toolCount").GetInt32());
        Assert.Contains(CoverageTool, tools);
        Assert.Equal("Scan engine modules, profiles and coverage", domains["scan"].GetProperty("description").GetString());
    }

    // ---- scan_module_list

    [Fact]
    public async Task ScanModuleList_AnswersWithAPageOfTheCatalog_InIdOrder_EachItemTheServicesOwnSummary()
    {
        var expected = (await Catalog.ListAsync(ct: Ct)).OrderBy(module => module.Id, StringComparer.Ordinal).ToList();
        Assert.True(expected.Count >= 2, "the catalog should hold at least two modules to page over");

        var page = await CallAsync(ListTool, []);

        Assert.Equal(25, page.GetProperty("limit").GetInt32());
        Assert.Equal(expected.Count, page.GetProperty("total").GetInt32());
        Assert.Equal(expected.Count > 25, page.GetProperty("hasMore").GetBoolean());
        Assert.False(page.TryGetProperty("message", out _), "a page with items has nothing to explain");
        var items = page.GetProperty("items").EnumerateArray().ToList();
        Assert.Equal(expected.Select(module => module.Id).Take(25), items.Select(Id));
        for (var index = 0; index < items.Count; index++)
        {
            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(items[index].GetRawText()), ToNode(expected[index])), $"the item for {expected[index].Id} differs from the service's summary");
            Assert.True(Size(items[index]) <= MaxListItemBytes, $"the item for {expected[index].Id} is {Size(items[index])} bytes");
        }
    }

    [Fact]
    public async Task ScanModuleList_WalkedOneModuleAtATime_ReturnsEveryModuleOnce_InIdOrder()
    {
        var all = (await Catalog.ListAsync(ct: Ct)).Select(module => module.Id).Order(StringComparer.Ordinal).ToList();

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
    public async Task ScanModuleList_EachFilter_ReturnsWhatTheCatalogHoldsForIt_AndTheValuesOfOneFilterCoverTheCatalog()
    {
        var all = await Catalog.ListAsync(ct: Ct);

        foreach (var (argument, values) in new (string Argument, IReadOnlyList<string> Values)[]
        {
            ("priority", ScanPriorities.All),
            ("moduleClass", ScanModuleClasses.All),
            ("status", ScanModuleStatuses.All),
        })
        {
            var together = 0;
            foreach (var value in values)
            {
                var expected = await FilteredIdsAsync(argument, value);

                var page = await CallAsync(ListTool, new() { [argument] = value });

                Assert.Equal(expected, page.GetProperty("items").EnumerateArray().Select(Id));
                Assert.Equal(expected.Count, page.GetProperty("total").GetInt32());
                together += expected.Count;
            }

            // Each module has exactly one priority, one class and one status, so a filter that did nothing would add up to more.
            Assert.Equal(all.Count, together);
        }
    }

    [Fact]
    public async Task ScanModuleList_FiltersCombine_AndAreReadInAnyCaseAndTrimmed()
    {
        var module = (await Catalog.ListAsync(ct: Ct))[0];

        var page = await CallAsync(ListTool, new()
        {
            ["priority"] = $" {module.Priority.ToLowerInvariant()} ",
            ["moduleClass"] = module.Class.ToUpperInvariant(),
            ["status"] = module.Status,
        });

        var expected = (await Catalog.ListAsync(module.Priority, module.Class, module.Status, Ct)).Select(candidate => candidate.Id).Order(StringComparer.Ordinal).ToList();
        Assert.Contains(module.Id, expected);
        Assert.Equal(expected, page.GetProperty("items").EnumerateArray().Select(Id));
    }

    [Fact]
    public async Task ScanModuleList_AFilterThatMatchesNothing_SaysWhatWasSearched_AndHowToWidenIt()
    {
        var all = await Catalog.ListAsync(ct: Ct);
        var emptyPriority = ScanPriorities.All.FirstOrDefault(priority => all.All(module => module.Priority != priority));
        var emptyStatus = ScanModuleStatuses.All.FirstOrDefault(status => all.All(module => module.Status != status));
        Assert.True(emptyPriority is not null && emptyStatus is not null, "the catalog holds a module of every priority and every status, so there is no empty filter to test");

        var byPriority = await CallAsync(ListTool, new() { ["priority"] = emptyPriority.ToLowerInvariant() });
        var combined = await CallAsync(ListTool, new() { ["status"] = $" {emptyStatus.ToUpperInvariant()} ", ["moduleClass"] = all[0].Class });

        AssertEmpty(byPriority, $"There are no scan modules with priority '{emptyPriority}'. Omit priority to widen the search.");
        AssertEmpty(combined, $"There are no scan modules with class '{all[0].Class}' and status '{emptyStatus}'. Omit moduleClass or status to widen the search.");
    }

    [Theory]
    [InlineData("priority", "P9", "Unknown priority 'P9'. Valid values: " + ScanPriorities.Names + ".")]
    [InlineData("moduleClass", "malwarex", "Unknown module class 'malwarex'. Valid values: " + ScanModuleClasses.Names + ".")]
    [InlineData("status", "ready", "Unknown status 'ready'. Valid values: " + ScanModuleStatuses.Names + ".")]
    public async Task ScanModuleList_AFilterThatIsNotOneOfItsValues_IsRefused_WithTheValidValues(string argument, string value, string reason)
    {
        var text = await CallFailingAsync(ListTool, new() { [argument] = value });

        Assert.Equal($"VALIDATION: {reason}", text);
    }

    [Theory]
    [InlineData("priority")]
    [InlineData("moduleClass")]
    [InlineData("status")]
    public async Task ScanModuleList_ARefusedFilter_NeverCarriesTheCallersTextUnchecked(string argument)
    {
        var hostile = "bad\u200B\u0007value" + new string('x', 100);

        var text = await CallFailingAsync(ListTool, new() { [argument] = hostile });

        Assert.StartsWith("VALIDATION: Unknown ", text, StringComparison.Ordinal);
        Assert.DoesNotContain("\u200B", text, StringComparison.Ordinal);
        Assert.DoesNotContain("\u0007", text, StringComparison.Ordinal);
        Assert.DoesNotContain(new string('x', 65), text, StringComparison.Ordinal);
        Assert.Contains("bad??value", text, StringComparison.Ordinal);
        Assert.Contains("...'.", text, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("priority")]
    [InlineData("moduleClass")]
    [InlineData("status")]
    public async Task ScanModuleList_ACursor_IsBoundToEachFilter_SoOneFromAnotherSearchIsRefused(string filter)
    {
        var all = await Catalog.ListAsync(ct: Ct);
        var (first, other) = TwoValuesOf(filter, all);
        var cursor = await NextCursorAsync(new() { [filter] = first });

        Assert.Equal(AnotherSearch, await CallFailingAsync(ListTool, new() { [filter] = other, ["cursor"] = cursor }));
        Assert.Equal(AnotherSearch, await CallFailingAsync(ListTool, new() { ["cursor"] = cursor }));
        // The same search, however the filter is written, takes its cursor back.
        var again = await CallAsync(ListTool, new() { [filter] = $" {first.ToUpperInvariant()} ", ["cursor"] = cursor, ["limit"] = 100 });
        Assert.Equal((await FilteredIdsAsync(filter, first)).Skip(1), again.GetProperty("items").EnumerateArray().Select(Id));
    }

    [Fact]
    public async Task ScanModuleList_ACursorOfAnotherTool_IsRefused_AndSoIsOneOfThisToolElsewhere()
    {
        var scan = await NextCursorAsync([]);
        var cells = (await CallAsync("cell_list", new() { ["limit"] = 1 })).GetProperty("nextCursor").GetString();

        Assert.Equal(AnotherSearch, await CallFailingAsync("cell_list", new() { ["cursor"] = scan }));
        Assert.Equal(AnotherSearch, await CallFailingAsync("catalog_list_modules", new() { ["cursor"] = scan }));
        Assert.Equal(AnotherSearch, await CallFailingAsync(ListTool, new() { ["cursor"] = cells }));
    }

    // ---- scan_module_get

    [Fact]
    public async Task ScanModuleGet_ReturnsTheDetailOfEveryModule_EqualToTheServicesOwn_WellUnderThePayloadBound()
    {
        var largest = 0;
        foreach (var module in Catalog.Modules)
        {
            var (answer, raw) = await CallRawAsync(GetTool, new() { ["scanModuleId"] = module.Id });

            Assert.True(JsonNode.DeepEquals(JsonNode.Parse(raw), ToNode(module)), $"the detail of {module.Id} differs from the service's");
            Assert.Equal(JsonValueKind.Object, answer.GetProperty("options").GetProperty("schema").ValueKind);
            Assert.Equal(module.Prerequisites.Count, answer.GetProperty("prerequisites").GetArrayLength());
            Assert.Equal(module.IdentityRoles.Count, answer.GetProperty("identityRoles").GetArrayLength());
            Assert.Equal(module.Egress.Count, answer.GetProperty("egress").GetArrayLength());
            Assert.Equal(module.Docs.Count, answer.GetProperty("docs").GetArrayLength());
            largest = Math.Max(largest, Encoding.UTF8.GetByteCount(raw));
        }

        Assert.True(largest <= MaxAnswerBytes, $"the largest scan_module_get answer is {largest} bytes, over the {MaxAnswerBytes} bound");
    }

    [Fact]
    public async Task ScanModuleGet_AnUnknownId_IsNotFound_AndTheIdIsMadeSafeBeforeItIsEchoed()
    {
        var exact = Catalog.Modules[0].Id;
        var unknown = await CallFailingAsync(GetTool, new() { ["scanModuleId"] = "no-such-module" });
        var hostile = await CallFailingAsync(GetTool, new() { ["scanModuleId"] = "zero\u200Bwidth\u0007" + new string('y', 100) });
        var wrongCase = await CallFailingAsync(GetTool, new() { ["scanModuleId"] = exact.ToUpperInvariant() });

        Assert.Equal("NOT_FOUND: Scan module 'no-such-module' not found.", unknown);
        Assert.Equal($"NOT_FOUND: Scan module 'zero?width?{new string('y', 64 - "zero?width?".Length)}...' not found.", hostile);
        // A module id is written exactly: a manifest key is never case-folded either.
        Assert.Equal($"NOT_FOUND: Scan module '{exact.ToUpperInvariant()}' not found.", wrongCase);
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    public async Task ScanModuleGet_ABlankId_IsRefusedBeforeAnythingIsLookedUp(string blank)
    {
        var text = await CallFailingAsync(GetTool, new() { ["scanModuleId"] = blank });

        Assert.Equal("VALIDATION: scanModuleId is required.", text);
    }

    // ---- scan_profile_resolve

    [Theory]
    [MemberData(nameof(CellTypes))]
    public async Task ScanProfileResolve_WithoutAManifest_ReturnsTheCatalogsDefaults_ForEveryCellType(string cellType)
    {
        var defaults = Catalog.GetDefaults(cellType);
        var catalogIds = Catalog.Modules.Select(module => module.Id).Order(StringComparer.Ordinal).ToList();

        var (profile, raw) = await CallRawAsync(ResolveTool, new() { ["cellType"] = cellType });

        Assert.Equal(cellType, profile.GetProperty("cellType").GetString());
        Assert.Equal(ScanProfileSources.Defaults, profile.GetProperty("source").GetString());
        Assert.Empty(profile.GetProperty("warnings").EnumerateArray());
        Assert.Empty(profile.GetProperty("passThroughKeys").EnumerateArray());
        var entries = profile.GetProperty("entries").EnumerateArray().ToList();
        Assert.Equal(catalogIds, entries.Select(Id));
        foreach (var entry in entries)
        {
            var expected = defaults[Id(entry)];
            Assert.Equal((expected.Enabled, expected.Mode, expected.Required), (entry.GetProperty("enabled").GetBoolean(), entry.GetProperty("mode").GetString(), entry.GetProperty("required").GetBoolean()));
            Assert.Equal(ScanEntrySources.Default, entry.GetProperty("source").GetString());
            // Whether it will run is read from the descriptor file (switched on, and a script named there), not from a service.
            var enabled = ScanSourceCatalog.DefaultEnabled(Id(entry), cellType);
            Assert.Equal(ScanSourceCatalog.WillRun(Id(entry), enabled), entry.GetProperty("willRun").GetBoolean());
            Assert.Equal(ScanSourceCatalog.SkipReason(Id(entry), enabled), entry.TryGetProperty("skipReason", out var reason) ? reason.GetString() : null);
            Assert.Equal(JsonValueKind.Object, entry.GetProperty("options").ValueKind);
        }

        Assert.True(Encoding.UTF8.GetByteCount(raw) <= MaxAnswerBytes, $"the {cellType} profile is {Encoding.UTF8.GetByteCount(raw)} bytes, over the {MaxAnswerBytes} bound");
    }

    [Fact]
    public async Task ScanProfileResolve_TheDefaultsDifferByCellType_SoTheArgumentReallyChoosesTheProfile()
    {
        var profiles = new List<string>();
        foreach (var cellType in ScanCellTypes.All)
        {
            var profile = await CallAsync(ResolveTool, new() { ["cellType"] = cellType });
            profiles.Add(string.Join(',', profile.GetProperty("entries").EnumerateArray().Select(entry => $"{Id(entry)}:{entry.GetProperty("enabled").GetBoolean()}:{entry.GetProperty("mode").GetString()}:{entry.GetProperty("required").GetBoolean()}")));
        }

        Assert.True(profiles.Distinct(StringComparer.Ordinal).Count() > 1, "every CELL type resolved to the same profile");
    }

    [Fact]
    public async Task ScanProfileResolve_TheCellType_IsReadInAnyCaseAndTrimmed_AndAnswersInItsCanonicalSpelling()
    {
        var profile = await CallAsync(ResolveTool, new() { ["cellType"] = $"  {ScanCellTypes.RecoveryTwinPersistent.ToUpperInvariant()} " });

        Assert.Equal(ScanCellTypes.RecoveryTwinPersistent, profile.GetProperty("cellType").GetString());
    }

    [Fact]
    public async Task ScanProfileResolve_AnUnknownCellType_IsRefused_WithTheValidValues_AndTheTextIsMadeSafe()
    {
        var unknown = await CallFailingAsync(ResolveTool, new() { ["cellType"] = "mars" });
        var hostile = await CallFailingAsync(ResolveTool, new() { ["cellType"] = "a\u200Bb\u0007" + new string('z', 100) });

        Assert.Equal($"VALIDATION: Unknown CELL type 'mars'. Valid values: {ScanCellTypes.Names}.", unknown);
        Assert.Equal($"VALIDATION: Unknown CELL type 'a?b?{new string('z', 64 - 4)}...'. Valid values: {ScanCellTypes.Names}.", hostile);
    }

    [Theory]
    [InlineData("")]
    [InlineData("  ")]
    public async Task ScanProfileResolve_ABlankCellType_IsRefused(string blank)
    {
        var text = await CallFailingAsync(ResolveTool, new() { ["cellType"] = blank });

        Assert.Equal("VALIDATION: cellType is required.", text);
    }

    [Fact]
    public async Task ScanProfileResolve_WithAManifest_LaysItsScanEntriesOverTheDefaults_ThroughTheDeployedWiring()
    {
        // A module that runs by default in some CELL type, so that switching it off is a change the profile must show.
        var module = Catalog.Modules.First(candidate => CellTypesWhereEnabled(candidate.Id).Count > 0);
        var cellType = CellTypesWhereEnabled(module.Id)[0];
        var manifest = await CreateManifestAsync(Recovery + $"spec:\n  modules:\n    {module.Id}:\n      enabled: false\n    {module.Id}x:\n      enabled: true\n");

        var profile = await CallAsync(ResolveTool, new() { ["cellType"] = cellType, ["manifestId"] = manifest.Id });
        var defaults = await CallAsync(ResolveTool, new() { ["cellType"] = cellType });

        Assert.Equal(ScanProfileSources.Overrides, profile.GetProperty("source").GetString());
        Assert.Equal([$"{module.Id}x"], profile.GetProperty("passThroughKeys").EnumerateArray().Select(key => key.GetString()));
        Assert.Equal([$"Module key '{module.Id}x' is not a scan module and passes through unchanged; did you mean '{module.Id}'?"], profile.GetProperty("warnings").EnumerateArray().Select(warning => warning.GetString()));
        var changed = profile.GetProperty("entries").EnumerateArray().Single(entry => Id(entry) == module.Id);
        Assert.Equal((false, false, ScanEntrySources.Override, ScanSkipReasons.Disabled), (changed.GetProperty("enabled").GetBoolean(), changed.GetProperty("willRun").GetBoolean(), changed.GetProperty("source").GetString(), changed.GetProperty("skipReason").GetString()));
        // Every other entry is what the defaults say.
        Assert.Equal(
            defaults.GetProperty("entries").EnumerateArray().Where(entry => Id(entry) != module.Id).Select(entry => entry.GetRawText()),
            profile.GetProperty("entries").EnumerateArray().Where(entry => Id(entry) != module.Id).Select(entry => entry.GetRawText()));
    }

    [Fact]
    public async Task ScanProfileResolve_AManifestThatSwitchesAModuleOn_SaysWhatItsDescriptorSays_ForEveryCellType()
    {
        // A module that is off by default in every CELL type (read from the descriptors), so that switching it on is a change the profile must show.
        var id = ScanSourceCatalog.Ids.First(candidate => ScanCellTypes.All.All(cellType => !ScanSourceCatalog.DefaultEnabled(candidate, cellType)));
        var manifest = await CreateManifestAsync(Recovery + $"spec:\n  modules:\n    {id}:\n      enabled: true\n");

        foreach (var cellType in ScanCellTypes.All)
        {
            var profile = await CallAsync(ResolveTool, new() { ["cellType"] = cellType, ["manifestId"] = manifest.Id });

            var changed = profile.GetProperty("entries").EnumerateArray().Single(entry => Id(entry) == id);
            Assert.Equal(
                (true, ScanEntrySources.Override, ScanSourceCatalog.WillRun(id, enabled: true), ScanSourceCatalog.SkipReason(id, enabled: true)),
                (changed.GetProperty("enabled").GetBoolean(), changed.GetProperty("source").GetString(), changed.GetProperty("willRun").GetBoolean(), changed.TryGetProperty("skipReason", out var reason) ? reason.GetString() : null));
        }
    }

    [Fact]
    public async Task ScanProfileResolve_ForAModuleThatNamesAScript_SaysItWillRun_AndForOneThatDoesNot_SaysNotImplemented()
    {
        // Three modules made here, so that what each one says follows from what the test wrote and not from the repository's descriptors:
        // switched on with a script, switched on with none, and switched off with a script.
        using var temp = TempCatalog.With(
            TempCatalog.Descriptor("on-and-scripted", descriptor => { TempCatalog.SwitchOnOnlyIn(descriptor, ScanCellTypes.ValidationTwin); descriptor["implementation"] = new JsonObject { ["script"] = "on-and-scripted.ps1" }; }),
            TempCatalog.Descriptor("on-and-unscripted", descriptor => TempCatalog.SwitchOnOnlyIn(descriptor, ScanCellTypes.ValidationTwin)),
            TempCatalog.Descriptor("off-and-scripted", descriptor => { TempCatalog.SwitchOnOnlyIn(descriptor); descriptor["implementation"] = new JsonObject { ["script"] = "off-and-scripted.ps1" }; }));
        var catalog = new ScanCatalogService(temp.Path);

        var profile = ToNode(await ScanTools.ResolveScanProfile(catalog, new Mock<IManifestService>(MockBehavior.Strict).Object, ScanCellTypes.ValidationTwin, null, Ct))!;

        var entries = profile["entries"]!.AsArray().ToDictionary(entry => entry!["id"]!.GetValue<string>(), entry => entry!, StringComparer.Ordinal);
        Assert.Equal((true, (string?)null), (entries["on-and-scripted"]["willRun"]!.GetValue<bool>(), entries["on-and-scripted"]["skipReason"]?.GetValue<string>()));
        Assert.Equal((false, "not-implemented"), (entries["on-and-unscripted"]["willRun"]!.GetValue<bool>(), entries["on-and-unscripted"]["skipReason"]!.GetValue<string>()));
        Assert.Equal((false, "disabled"), (entries["off-and-scripted"]["willRun"]!.GetValue<bool>(), entries["off-and-scripted"]["skipReason"]!.GetValue<string>()));
    }

    [Fact]
    public async Task ScanModuleGet_ForAModuleThatNamesAScript_AnswersWithTheMembersItAlwaysHas_AndNoneForTheScript()
    {
        using var temp = TempCatalog.WithAllSource("defender-posture");
        var catalog = new ScanCatalogService(temp.Path);

        var detail = await ScanTools.GetScanModule(catalog, "defender-posture", Ct);
        var members = ToNode(detail)!.AsObject().Select(member => member.Key).Order(StringComparer.Ordinal).ToList();

        Assert.Equal("defender-posture.ps1", detail.ImplementationScript);
        Assert.Equal(
            ["appliesTo", "billing", "billingModel", "class", "defaults", "displayName", "docs", "egress", "group", "id", "identityRoles", "options", "prerequisiteKinds", "prerequisites", "priority", "status", "verdictSource", "weight"],
            members);
    }

    [Fact]
    public async Task ScanProfileResolve_AManifestWithoutScanEntries_ResolvesTheDefaults()
    {
        var plain = await CreateManifestAsync(Recovery);
        var seeded = DemoScenarios.All(DateTimeOffset.UtcNow).First(scenario => scenario.Id == "default").Manifests[0];
        var defaults = (await CallAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.ValidationTwin })).GetRawText();

        var fromNew = await CallAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.ValidationTwin, ["manifestId"] = plain.Id });
        var fromSeeded = await CallAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.ValidationTwin, ["manifestId"] = seeded.Id });

        Assert.Equal(defaults, fromNew.GetRawText());
        Assert.Equal(defaults, fromSeeded.GetRawText());
    }

    [Fact]
    public async Task ScanProfileResolve_AManifestThatBreaksARule_IsRefused_WithTheRulesOwnMessages()
    {
        var advisory = Catalog.Modules.First(module => module.Defaults.Values.Any(cell => cell.Mode == ScanModes.Advisory));
        var manifest = await CreateManifestAsync(Recovery + $"spec:\n  modules:\n    {advisory.Id}:\n      enabled: true\n      mode: advisory\n      required: true\n");

        var text = await CallFailingAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.ValidationTwin, ["manifestId"] = manifest.Id });

        Assert.Equal($"VALIDATION: Module '{advisory.Id}': required:true needs mode 'gate'", text);
    }

    [Fact]
    public async Task ScanProfileResolve_AnUnknownManifest_IsNotFound_AndABadCellTypeIsRefusedFirst()
    {
        var missing = await CallFailingAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.Forensic, ["manifestId"] = "mfst-nobody" });
        var both = await CallFailingAsync(ResolveTool, new() { ["cellType"] = "mars", ["manifestId"] = "mfst-nobody" });

        Assert.Equal("NOT_FOUND: Manifest 'mfst-nobody' not found.", missing);
        Assert.Equal($"VALIDATION: Unknown CELL type 'mars'. Valid values: {ScanCellTypes.Names}.", both);
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    public async Task ScanProfileResolve_ABlankManifestId_MeansNoManifest(string blank)
    {
        var withoutOne = await CallAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.Analytics });

        var blanked = await CallAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.Analytics, ["manifestId"] = blank });

        Assert.Equal(withoutOne.GetRawText(), blanked.GetRawText());
    }

    // ---- dr_scan_coverage

    [Theory]
    [MemberData(nameof(DrillsWithCoverage))]
    public async Task DrScanCoverage_OfADrillThatCarriesIt_ReturnsOneBoundedRowForEachModuleThatRan(string operationId)
    {
        var stored = (await demo.Services.GetRequiredService<IDrValidationService>().GetScanCoverageAsync(operationId, Ct))!;

        var (answer, raw) = await CallRawAsync(CoverageTool, new() { ["operationId"] = operationId });

        Assert.False(answer.TryGetProperty("message", out _), "a drill with coverage has nothing to explain");
        var coverage = answer.GetProperty("coverage");
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(coverage.GetRawText()), ToNode(stored)), "the coverage differs from the service's");
        Assert.Contains(coverage.GetProperty("overall").GetString(), ScanOverallResults.All);
        var catalogIds = Catalog.Modules.Select(module => module.Id).ToHashSet(StringComparer.Ordinal);
        var rows = coverage.GetProperty("modules").EnumerateArray().ToList();
        Assert.NotEmpty(rows);
        Assert.True(rows.Count <= catalogIds.Count, "more rows than the catalog has modules");
        Assert.Equal(rows.Count, rows.Select(Id).Distinct(StringComparer.Ordinal).Count());
        Assert.All(rows, row =>
        {
            Assert.Contains(Id(row), catalogIds);
            Assert.Contains(row.GetProperty("mode").GetString(), ScanModes.All);
            Assert.Contains(row.GetProperty("state").GetString(), ScanCoverageStates.All);
            Assert.Equal(ScanFindingSeverities.All.Order(StringComparer.Ordinal), row.GetProperty("findingCounts").EnumerateObject().Select(count => count.Name).Order(StringComparer.Ordinal));
        });
        Assert.True(Encoding.UTF8.GetByteCount(raw) <= MaxAnswerBytes, $"the coverage of {operationId} is {Encoding.UTF8.GetByteCount(raw)} bytes");
    }

    [Theory]
    [MemberData(nameof(DrillsWithCoverage))]
    public async Task DrScanCoverage_CopiesNoFindingTextAndNoResourceReference_OnlyCounts(string operationId)
    {
        // The seeded samples carry finding titles and resource references (examples); the answer holds none of them.
        var (_, raw) = await CallRawAsync(CoverageTool, new() { ["operationId"] = operationId });

        foreach (var forbidden in new[] { "Example", "restored/", "vm-twin", "title", "resourceRef", "evidence", "category", "f-00" })
        {
            Assert.DoesNotContain(forbidden, raw, StringComparison.OrdinalIgnoreCase);
        }
    }

    [Fact]
    public async Task DrScanCoverage_OfASucceededDrillWithoutCoverage_SaysSo_AndWhereToLookElsewhere_WithoutAnError()
    {
        var withoutCoverage = SeededOperations.First(operation => operation.Status == OperationStatus.Succeeded && operation.ScanCoverage is null && operation.OperationType.StartsWith("dr-", StringComparison.Ordinal));

        var answer = await CallAsync(CoverageTool, new() { ["operationId"] = withoutCoverage.Id });

        Assert.False(answer.TryGetProperty("coverage", out _), "no coverage member for a drill without coverage");
        var message = answer.GetProperty("message").GetString()!;
        Assert.StartsWith("No scan coverage is recorded for this drill", message, StringComparison.Ordinal);
        // The way on names tools, and a tool that is renamed or removed must not leave a hint that points at nothing.
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).Select(tool => tool.Name).ToHashSet(StringComparer.Ordinal);
        var named = ToolNamePattern().Matches(message).Select(match => match.Value).ToList();
        Assert.Contains("dr_history", named);
        Assert.Contains(ResolveTool, named);
        Assert.All(named, name => Assert.Contains(name, tools));
    }

    [Fact]
    public async Task DrScanCoverage_AnUnknownOperation_IsNotFound()
    {
        var text = await CallFailingAsync(CoverageTool, new() { ["operationId"] = "op-nobody" });

        Assert.Equal("NOT_FOUND: Operation 'op-nobody' not found.", text);
    }

    [Theory]
    [MemberData(nameof(DrillsThatHaveNotSucceeded))]
    public async Task DrScanCoverage_BeforeTheOperationHasSucceeded_IsABusinessRuleRefusal(string operationId, string status)
    {
        var text = await CallFailingAsync(CoverageTool, new() { ["operationId"] = operationId });

        Assert.Equal($"BUSINESS_RULE: Operation '{operationId}' has no scan coverage: coverage exists once the operation has succeeded, and its status is {status}.", text);
    }

    [Theory]
    [InlineData("")]
    [InlineData("  ")]
    public async Task DrScanCoverage_ABlankOperationId_IsRefused(string blank)
    {
        var text = await CallFailingAsync(CoverageTool, new() { ["operationId"] = blank });

        Assert.Equal("VALIDATION: operationId is required.", text);
    }

    // ---- the one recorded change to an existing output

    [Fact]
    public async Task DrStatus_OfADrillWithoutCoverage_HasNoScanCoverageMember_AndOfOneWithCoverageHasIt()
    {
        var with = SeededOperations.First(operation => operation.ScanCoverage is not null);
        var without = SeededOperations.First(operation => operation.Status == OperationStatus.Succeeded && operation.ScanCoverage is null);

        var seeded = await CallAsync("dr_status", new() { ["operationId"] = with.Id });
        var plain = await CallAsync("dr_status", new() { ["operationId"] = without.Id });

        Assert.Equal(with.ScanCoverage!.Overall, seeded.GetProperty("scanCoverage").GetProperty("overall").GetString());
        Assert.False(plain.TryGetProperty("scanCoverage", out _), "a null coverage adds nothing to the output");
    }

    [Fact]
    public async Task DrHistory_CarriesTheScanCoverageOfTheDrillsThatHaveIt_AndOnlyThose()
    {
        var withCoverage = SeededOperations.Where(operation => operation.ScanCoverage is not null).ToList();

        var page = await CallAsync("dr_history", new() { ["cellId"] = withCoverage[0].CellId, ["limit"] = 100 });

        var items = page.GetProperty("items").EnumerateArray().ToList();
        Assert.All(items, item => Assert.Equal(withCoverage.Any(operation => operation.Id == Id(item)), item.TryGetProperty("scanCoverage", out _)));
        Assert.Contains(items, item => item.TryGetProperty("scanCoverage", out _));
    }

    // ---- the tools read, and change nothing

    [Fact]
    public async Task TheScanTools_ChangeNothingTheServicesStore_WhateverTheyAreAsked()
    {
        var manifest = await CreateManifestAsync(Recovery + $"spec:\n  modules:\n    {Catalog.Modules[0].Id}:\n      enabled: false\n");
        var before = await SnapshotAsync(manifest.Id);

        await CallAsync(ListTool, new() { ["priority"] = ScanPriorities.P1, ["limit"] = 1 });
        await CallAsync(GetTool, new() { ["scanModuleId"] = Catalog.Modules[0].Id });
        await CallAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.Forensic });
        await CallAsync(ResolveTool, new() { ["cellType"] = ScanCellTypes.Forensic, ["manifestId"] = manifest.Id });
        foreach (var operation in SeededOperations.Where(operation => operation.Status == OperationStatus.Succeeded))
        {
            await CallAsync(CoverageTool, new() { ["operationId"] = operation.Id });
        }

        await CallFailingAsync(GetTool, new() { ["scanModuleId"] = "nobody" });
        await CallFailingAsync(CoverageTool, new() { ["operationId"] = "op-nobody" });

        Assert.Equal(before, await SnapshotAsync(manifest.Id));
    }

    // ---- what each tool decides for itself (the services are doubles here, so only the tool's own choices are tested)

    [Fact]
    public async Task ScanProfileResolve_AsksTheCatalogWithoutAManifestId_AndTheManifestServiceWithOne()
    {
        var defaults = NewResolution(ScanProfileSources.Defaults);
        var overridden = NewResolution(ScanProfileSources.Overrides);
        var catalog = new Mock<IScanCatalogService>(MockBehavior.Strict);
        catalog.Setup(service => service.ResolveProfile(ScanCellTypes.Forensic, null)).Returns(defaults);
        var manifests = new Mock<IManifestService>(MockBehavior.Strict);
        manifests.Setup(service => service.ResolveScanProfileAsync("mfst-1", ScanCellTypes.Forensic, It.IsAny<CancellationToken>())).ReturnsAsync(overridden);

        // No manifest id, or one that is only blank, is the catalog alone; any other call on a strict double fails the test.
        Assert.Same(defaults, await ScanTools.ResolveScanProfile(catalog.Object, manifests.Object, ScanCellTypes.Forensic, null, Ct));
        Assert.Same(defaults, await ScanTools.ResolveScanProfile(catalog.Object, manifests.Object, ScanCellTypes.Forensic, "  ", Ct));
        Assert.Same(overridden, await ScanTools.ResolveScanProfile(catalog.Object, manifests.Object, ScanCellTypes.Forensic, "mfst-1", Ct));
        catalog.Verify(service => service.ResolveProfile(It.IsAny<string>(), It.IsAny<IReadOnlyDictionary<string, JsonElement>?>()), Times.Exactly(2));
        manifests.Verify(service => service.ResolveScanProfileAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Once);
    }

    [Fact]
    public async Task DrScanCoverage_AnswersTheCoverageItself_OrTheFixedMessageWhenThereIsNone()
    {
        var coverage = new DrScanCoverage { OperationId = "op-1", CellType = ScanCellTypes.Forensic, Overall = ScanOverallResults.Pass, SecurityHealth = 1, Modules = [], RecommendedNotRun = [] };
        var dr = new Mock<IDrValidationService>(MockBehavior.Strict);
        dr.Setup(service => service.GetScanCoverageAsync("op-with", It.IsAny<CancellationToken>())).ReturnsAsync(coverage);
        dr.Setup(service => service.GetScanCoverageAsync("op-without", It.IsAny<CancellationToken>())).ReturnsAsync((DrScanCoverage?)null);

        var with = await DrTools.GetDrScanCoverage(dr.Object, "op-with", Ct);
        var without = await DrTools.GetDrScanCoverage(dr.Object, "op-without", Ct);

        Assert.Same(coverage, with.Coverage);
        Assert.Null(with.Message);
        Assert.Null(without.Coverage);
        Assert.Equal(DrScanCoverageReply.NoCoverageMessage, without.Message);
    }

    [Fact]
    public async Task ScanModuleList_SaysWhatItSearched_InTheCanonicalSpelling_WhenTheServiceHasNothing_AndTakesBlankFiltersForNone()
    {
        var catalog = new Mock<IScanCatalogService>();
        catalog.Setup(service => service.ListAsync(It.IsAny<string?>(), It.IsAny<string?>(), It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync([]);

        var unfiltered = await ScanTools.ListScanModules(catalog.Object, null, null, null, 25, null, Ct);
        var empty = await ScanTools.ListScanModules(catalog.Object, "", "", "", 25, null, Ct);
        var blank = await ScanTools.ListScanModules(catalog.Object, " ", "\t", "  ", 25, null, Ct);
        var priority = await ScanTools.ListScanModules(catalog.Object, "p1", null, null, 25, null, Ct);
        var moduleClass = await ScanTools.ListScanModules(catalog.Object, null, " MALWARE ", null, 25, null, Ct);
        var status = await ScanTools.ListScanModules(catalog.Object, null, null, "Planned", 25, null, Ct);
        var all = await ScanTools.ListScanModules(catalog.Object, "P2", "Egress", "SPIKED", 25, null, Ct);

        Assert.Equal("There are no scan modules in the catalog.", unfiltered.Message);
        Assert.Equal("There are no scan modules in the catalog.", empty.Message);
        Assert.Equal("There are no scan modules in the catalog.", blank.Message);
        Assert.Equal("There are no scan modules with priority 'P1'. Omit priority to widen the search.", priority.Message);
        Assert.Equal("There are no scan modules with class 'malware'. Omit moduleClass to widen the search.", moduleClass.Message);
        Assert.Equal("There are no scan modules with status 'planned'. Omit status to widen the search.", status.Message);
        Assert.Equal("There are no scan modules with priority 'P2', class 'egress' and status 'spiked'. Omit priority, moduleClass or status to widen the search.", all.Message);
    }

    [Fact]
    public async Task ScanModuleList_PassesEachFilterToTheService_AsTheCallerWroteIt_InTheOrderItsParametersHave()
    {
        var module = new ScanModuleSummary
        {
            Id = "scan-a",
            DisplayName = "Scan A",
            Priority = ScanPriorities.P1,
            Group = "core-security",
            Status = ScanModuleStatuses.Planned,
            Class = ScanModuleClasses.Malware,
            AppliesTo = [],
            Defaults = new Dictionary<string, ScanCellDefault>(),
            BillingModel = "none",
            PrerequisiteKinds = [],
        };
        var catalog = new Mock<IScanCatalogService>(MockBehavior.Strict);
        catalog.Setup(service => service.ListAsync("one", "two", "three", It.IsAny<CancellationToken>())).ReturnsAsync([module]);

        var page = await ScanTools.ListScanModules(catalog.Object, "one", "two", "three", 25, null, Ct);

        Assert.Same(module, Assert.Single(page.Items));
        Assert.Null(page.Message);
    }

    // ---- who may call them, and what they can reach

    [Fact]
    public void TheScanTools_NeedTheReadRoles_AreReadOnly_AndTakeNoServiceThatReachesAzure()
    {
        var methods = typeof(ScanTools).GetMethods(BindingFlags.Public | BindingFlags.Static)
            .Where(method => method.GetCustomAttribute<McpServerToolAttribute>() is not null)
            .Append(typeof(DrTools).GetMethod(nameof(DrTools.GetDrScanCoverage))!)
            .ToList();
        var allowedParameters = new[] { typeof(IScanCatalogService), typeof(IManifestService), typeof(IDrValidationService), typeof(string), typeof(int), typeof(CancellationToken) };

        Assert.Equal(ScanToolNames.Order(StringComparer.Ordinal), methods.Select(method => method.GetCustomAttribute<McpServerToolAttribute>()!.Name!).Order(StringComparer.Ordinal));
        Assert.All(methods, method =>
        {
            Assert.True(method.GetCustomAttribute<McpServerToolAttribute>()!.ReadOnly, $"{method.Name} must be read-only");
            Assert.Null(method.GetCustomAttribute<AuthorizeAttribute>());
            Assert.All(method.GetParameters(), parameter => Assert.Contains(parameter.ParameterType, allowedParameters));
        });
        Assert.Equal(ForgeRoles.ReadAccess, typeof(ScanTools).GetCustomAttribute<AuthorizeAttribute>()?.Roles);
        Assert.Equal(ForgeRoles.ReadAccess, typeof(DrTools).GetCustomAttribute<AuthorizeAttribute>()?.Roles);
        // The class is not static, because the server registers a tool class as a type argument.
        Assert.False(typeof(ScanTools).IsAbstract && typeof(ScanTools).IsSealed, "ScanTools must not be a static class");
    }

    [Theory]
    [InlineData(ForgeRoles.Operator)]
    [InlineData(ForgeRoles.Automation)]
    public async Task ReadOnlyRoles_SeeEveryScanTool_AndMayCallThem(string role)
    {
        await using var factory = TestHosts.RealDeployment();
        await using var client = await McpTestClient.ConnectAsync(factory, TestIdentityProvider.CreateToken(role));

        var tools = (await client.ListToolsAsync(cancellationToken: Ct)).Select(tool => tool.Name).ToList();
        var page = await client.CallToolAsync(ListTool, cancellationToken: Ct);
        var missing = await client.CallToolAsync(CoverageTool, new Dictionary<string, object?> { ["operationId"] = "op-nobody" }, cancellationToken: Ct);

        Assert.All(ScanToolNames, name => Assert.Contains(name, tools));
        Assert.NotEqual(true, page.IsError);
        // Past the policy and into the service: the answer is the service's own refusal, not an authorization failure.
        Assert.True(missing.IsError);
        Assert.Equal("NOT_FOUND: Operation 'op-nobody' not found.", Text(missing));
    }

    [Fact]
    public async Task ACallerWithoutAnAppRole_IsRefusedAtTheTransportBeforeScanToolsAreDiscovered()
    {
        await using var factory = TestHosts.RealDeployment();

        var refusal = await Assert.ThrowsAsync<HttpRequestException>(() =>
            McpTestClient.ConnectAsync(factory, TestIdentityProvider.CreateToken()));

        Assert.Contains("403", refusal.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task EachScanTool_TakesTheArgumentsTheContractNames_EachDescribed_AndOnlyTheIdsAreRequired()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(tool => tool.Name, StringComparer.Ordinal);
        var expected = new Dictionary<string, (string[] Arguments, string[] Required)>(StringComparer.Ordinal)
        {
            [ListTool] = (["cursor", "limit", "moduleClass", "priority", "status"], []),
            [GetTool] = (["scanModuleId"], ["scanModuleId"]),
            [ResolveTool] = (["cellType", "manifestId"], ["cellType"]),
            [CoverageTool] = (["operationId"], ["operationId"]),
        };

        foreach (var (name, (arguments, required)) in expected)
        {
            var schema = tools[name].ProtocolTool.InputSchema;
            var properties = schema.GetProperty("properties").EnumerateObject().ToList();
            Assert.Equal(arguments, properties.Select(property => property.Name).Order(StringComparer.Ordinal));
            Assert.All(properties, property => Assert.False(string.IsNullOrWhiteSpace(property.Value.GetProperty("description").GetString()), $"{name}.{property.Name} has no description"));
            Assert.Equal(required, schema.TryGetProperty("required", out var listed) ? listed.EnumerateArray().Select(item => item.GetString()!).Order(StringComparer.Ordinal) : []);
        }
    }

    [Fact]
    public async Task ScanProfileResolve_IsDescribedWithTheRuleOfWillRun_AndWithWhatIsCheckedOnlyWhenADrillRuns()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(tool => tool.Name, StringComparer.Ordinal);

        var description = tools[ResolveTool].Description;

        Assert.Contains("A module will run when it is switched on and its descriptor names an implementation script; otherwise skipReason is disabled (switched off, which wins when both apply) or not-implemented (switched on, no script named).", description, StringComparison.Ordinal);
        Assert.Contains("live prerequisites and the script file are checked when a drill runs, so a module that will run can still be skipped then", description, StringComparison.Ordinal);
        Assert.DoesNotContain("profile alone", description, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task ScanModuleGet_IsDescribedAsHoldingTheIdsOfTheDocumentationSurfaces_AndThatIsWhatItAnswersWith()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(tool => tool.Name, StringComparer.Ordinal);
        var module = Catalog.Modules.First(candidate => candidate.Docs.Count > 0);

        var description = tools[GetTool].Description;
        var answer = await CallAsync(GetTool, new() { ["scanModuleId"] = module.Id });

        Assert.Contains("billing and the ids of the documentation surfaces it affects", description, StringComparison.Ordinal);
        Assert.DoesNotContain("link", description, StringComparison.OrdinalIgnoreCase);
        // What the description says is what the answer holds: surface ids such as S01, which nobody can follow as an address.
        Assert.NotEmpty(answer.GetProperty("docs").EnumerateArray());
        Assert.All(answer.GetProperty("docs").EnumerateArray(), doc => Assert.Matches("^S[0-9]{2}$", doc.GetString()!));
    }

    // ---- helpers

    private static ScanProfileResolution NewResolution(string source) => new()
    {
        CellType = ScanCellTypes.Forensic,
        Source = source,
        Entries = [],
        PassThroughKeys = [],
        Warnings = [],
    };

    private static string Id(JsonElement item) => item.GetProperty("id").GetString()!;

    private static int Size(JsonElement item) => Encoding.UTF8.GetByteCount(item.GetRawText());

    // What the MCP endpoint sends for a value: the options the SDK serializes a tool's answer with.
    private static JsonNode? ToNode<T>(T value) => JsonSerializer.SerializeToNode(value, McpJsonUtilities.DefaultOptions);

    private static void AssertEmpty(JsonElement page, string message)
    {
        Assert.Equal(0, page.GetProperty("items").GetArrayLength());
        Assert.Equal(0, page.GetProperty("total").GetInt32());
        Assert.False(page.GetProperty("hasMore").GetBoolean());
        Assert.False(page.TryGetProperty("nextCursor", out _));
        Assert.Equal(message, page.GetProperty("message").GetString());
    }

    // A value held by at least two modules, so a page of one has a cursor, and another value of the same filter.
    private static (string First, string Other) TwoValuesOf(string filter, IReadOnlyList<ScanModuleSummary> all)
    {
        var (read, vocabulary) = filter switch
        {
            "priority" => (new Func<ScanModuleSummary, string>(module => module.Priority), ScanPriorities.All),
            "moduleClass" => (module => module.Class, ScanModuleClasses.All),
            _ => (module => module.Status, ScanModuleStatuses.All),
        };

        var first = vocabulary.First(value => all.Count(module => read(module) == value) >= 2);
        return (first, vocabulary.First(value => value != first));
    }

    private async Task<List<string>> FilteredIdsAsync(string filter, string value) =>
        (await Catalog.ListAsync(
            priority: filter == "priority" ? value : null,
            moduleClass: filter == "moduleClass" ? value : null,
            status: filter == "status" ? value : null,
            ct: Ct)).Select(module => module.Id).Order(StringComparer.Ordinal).ToList();

    private async Task<string> NextCursorAsync(Dictionary<string, object?> arguments)
    {
        var call = new Dictionary<string, object?>(arguments);
        call.TryAdd("limit", 1);
        var page = await CallAsync(ListTool, call);
        Assert.True(page.GetProperty("hasMore").GetBoolean(), "the search should have a second page to take a cursor from");
        return page.GetProperty("nextCursor").GetString()!;
    }

    private List<string> CellTypesWhereEnabled(string moduleId) =>
        ScanCellTypes.All.Where(cellType => Catalog.GetDefaults(cellType)[moduleId].Enabled).ToList();

    private async Task<Manifest> CreateManifestAsync(string yaml) =>
        await demo.Services.GetRequiredService<IManifestService>().CreateAsync("cust-contoso", $"Scan tools {Guid.NewGuid():N}", yaml, Ct);

    // What the scan tools could plausibly write to, read back through the services' own interfaces.
    private async Task<string> SnapshotAsync(string manifestId)
    {
        var state = new
        {
            operations = await demo.Services.GetRequiredService<IDrValidationService>().ListAllAsync(ct: Ct),
            catalog = Catalog.Modules,
            manifest = await demo.Services.GetRequiredService<IManifestService>().GetByIdAsync(manifestId, Ct),
        };
        return JsonSerializer.Serialize(state);
    }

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

    [GeneratedRegex(@"\b[a-z]+(?:_[a-z]+)+\b")]
    private static partial Regex ToolNamePattern();
}
