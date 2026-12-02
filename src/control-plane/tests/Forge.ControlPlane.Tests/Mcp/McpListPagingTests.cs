using System.Reflection;
using System.Text.Json;
using Forge.ControlPlane.Mcp;
using Forge.ControlPlane.Mcp.Tools;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// What an agent gets from a tool that lists things (open item oi-paging). Each used to answer with the whole list,
/// however long it had grown. Now each answers with a page (<c>items</c>, <c>total</c>, <c>limit</c>, <c>hasMore</c>
/// and, when another page follows, <c>nextCursor</c>), at most <c>limit</c> items at a time, in an order the tool states,
/// so an agent can walk a list in steps it can afford. These tests call the seven list tools through the real MCP
/// endpoint on one demo host.
/// </summary>
public sealed class McpListPagingTests(McpErrorContractTests.DemoHost demo) : IClassFixture<McpErrorContractTests.DemoHost>
{
    private const string DemoCell = "cell-con-eus-01";

    private const string AnotherSearch = "VALIDATION: cursor belongs to a different search. Leave cursor out to start again with these filters.";

    private static readonly string[] EnvelopeProperties = ["items", "total", "limit", "hasMore", "nextCursor", "message"];

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // The lists whose items carry an id, which is also the order they come in.
    public static TheoryData<string> ListsOrderedById =>
        ["cell_list", "customer_list", "plugin_list", "catalog_list_partners", "catalog_list_modules", "scan_module_list", "stage_module_list", "dr_recoverability_list", "scenario_list"];

    private static readonly string[] ListToolNames =
        ["cell_list", "customer_list", "plugin_list", "plugin_audit", "catalog_list_partners", "catalog_list_modules", "dr_history", "scan_module_list", "stage_module_list", "stage_profile_resolve", "dr_recoverability_list", "scenario_list"];

    public static TheoryData<string> EveryListTool => [.. ListToolNames];

    [Theory]
    [MemberData(nameof(ListsOrderedById))]
    public async Task AListTool_AnswersWithAPage_NotABareList(string tool)
    {
        var page = await CallAsync(tool, []);

        Assert.Equal(JsonValueKind.Object, page.ValueKind);
        Assert.All(page.EnumerateObject(), property => Assert.Contains(property.Name, EnvelopeProperties));
        Assert.Equal(McpPaging.DefaultLimit, page.GetProperty("limit").GetInt32());
        var total = page.GetProperty("total").GetInt32();
        Assert.True(total >= 2, $"{tool} should have at least two demo items to page over, and has {total}");
        Assert.Equal(Math.Min(total, McpPaging.DefaultLimit), page.GetProperty("items").GetArrayLength());
        Assert.Equal(total > McpPaging.DefaultLimit, page.GetProperty("hasMore").GetBoolean());
    }

    [Theory]
    [MemberData(nameof(ListsOrderedById))]
    public async Task WalkingAListOneItemAtATime_ReturnsEveryItemOnce_InIdOrder(string tool)
    {
        var all = Ids(await WalkAsync(tool, [], limit: McpPaging.MaxLimit));

        var oneAtATime = Ids(await WalkAsync(tool, [], limit: 1));

        Assert.Equal(all, oneAtATime);
        Assert.Equal(all.Order(StringComparer.Ordinal), all);
        Assert.Equal(all.Count, all.Distinct().Count());
        Assert.True(all.Count >= 2, $"{tool} should have at least two demo items to page over");
    }

    [Fact]
    public async Task APageOfThree_SaysHowManyThereAre_AndHowToGetTheNextPage()
    {
        var page = await CallAsync("cell_list", new() { ["limit"] = 3 });

        Assert.Equal(3, page.GetProperty("items").GetArrayLength());
        Assert.True(page.GetProperty("total").GetInt32() > 3);
        Assert.True(page.GetProperty("hasMore").GetBoolean());
        Assert.False(string.IsNullOrEmpty(page.GetProperty("nextCursor").GetString()));
        Assert.False(page.TryGetProperty("message", out _), "a page with items has nothing to explain");
    }

    [Fact]
    public async Task PluginAudit_WalksNewestFirst_OneEntryAtATime()
    {
        var plugin = Ids(await WalkAsync("plugin_list", [], McpPaging.MaxLimit))[0];
        for (var i = 0; i < 2; i++)
        {
            var restart = await demo.Client.CallToolAsync("plugin_restart", new Dictionary<string, object?> { ["pluginId"] = plugin }, cancellationToken: Ct);
            Assert.NotEqual(true, restart.IsError);
        }

        var all = await WalkAsync("plugin_audit", new() { ["pluginId"] = plugin }, McpPaging.MaxLimit);
        var oneAtATime = await WalkAsync("plugin_audit", new() { ["pluginId"] = plugin }, 1);

        Assert.True(all.Count >= 5, $"a seeded plugin and two restarts leave at least five audit entries, and there are {all.Count}");
        Assert.Equal(all.Select(e => e.ToString()), oneAtATime.Select(e => e.ToString()));
        var times = all.Select(e => e.GetProperty("timestamp").GetDateTimeOffset()).ToList();
        Assert.Equal(times.OrderByDescending(t => t), times);
    }

    [Fact]
    public async Task DrHistory_WalksNewestFirst_AndKeepsItsDefaultPageOfTen()
    {
        for (var i = 0; i < 3; i++)
        {
            var scheduled = await demo.Client.CallToolAsync("dr_schedule", new Dictionary<string, object?>
            {
                ["cellId"] = DemoCell,
                ["cronExpression"] = "0 2 * * 0",
                ["testProfile"] = "smoke",
            }, cancellationToken: Ct);
            Assert.NotEqual(true, scheduled.IsError);
        }

        var firstPage = await CallAsync("dr_history", new() { ["cellId"] = DemoCell });
        var all = await WalkAsync("dr_history", new() { ["cellId"] = DemoCell }, McpPaging.MaxLimit);
        var oneAtATime = await WalkAsync("dr_history", new() { ["cellId"] = DemoCell }, 1);

        Assert.Equal(10, firstPage.GetProperty("limit").GetInt32());
        Assert.True(all.Count >= 3);
        Assert.Equal(all.Select(Id), oneAtATime.Select(Id));
        var times = all.Select(e => e.GetProperty("startedAt").GetDateTimeOffset()).ToList();
        Assert.Equal(times.OrderByDescending(t => t), times);
        Assert.Equal(all.Count, all.Select(Id).Distinct().Count());
    }

    [Theory]
    [MemberData(nameof(EveryListTool))]
    public async Task ALimitOutsideOneToAHundred_IsRefused_ByEveryListTool(string tool)
    {
        foreach (var limit in new[] { 0, -1, 101 })
        {
            var arguments = await ArgumentsAsync(tool);
            arguments["limit"] = limit;

            var text = await CallFailingAsync(tool, arguments);

            Assert.Equal("VALIDATION: limit must be between 1 and 100.", text);
        }
    }

    [Theory]
    [MemberData(nameof(EveryListTool))]
    public async Task ACursorThatIsNotOurs_IsRefused_ByEveryListTool(string tool)
    {
        var arguments = await ArgumentsAsync(tool);
        arguments["cursor"] = "garbage";

        var text = await CallFailingAsync(tool, arguments);

        Assert.Equal("VALIDATION: cursor isn't valid. Pass the nextCursor of the previous page, or leave cursor out for the first page.", text);
    }

    [Theory]
    [MemberData(nameof(EveryListTool))]
    public async Task ACursorFromAnotherListTool_IsRefused_ByEveryListTool(string tool)
    {
        await EnsureEntriesToPageOverAsync();

        // A position only means something in the list that made it, so no tool's cursor is a position in another's.
        foreach (var other in ListToolNames.Where(name => name != tool))
        {
            var otherArguments = await ArgumentsAsync(other);
            otherArguments["limit"] = 1;
            var cursor = (await CallAsync(other, otherArguments)).GetProperty("nextCursor").GetString()!;

            var arguments = await ArgumentsAsync(tool);
            arguments["cursor"] = cursor;

            Assert.True(await CallFailingAsync(tool, arguments) == AnotherSearch, $"{tool} accepted a cursor from {other}");
        }
    }

    [Fact]
    public async Task ACursorFromOneFilter_IsRefused_UnderAnotherFilterOrNone()
    {
        await EnsureEntriesToPageOverAsync();

        // The same tool with a different filter: before cursors were bound to their search, the position was read in the
        // other list and answered with an arbitrary slice and no error.
        var cells = (await CallAsync("cell_list", new() { ["limit"] = 1 })).GetProperty("nextCursor").GetString()!;
        var plugins = (await CallAsync("plugin_list", new() { ["limit"] = 1 })).GetProperty("nextCursor").GetString()!;
        var modules = (await CallAsync("catalog_list_modules", new() { ["limit"] = 1 })).GetProperty("nextCursor").GetString()!;
        var pluginId = Ids(await WalkAsync("plugin_list", [], McpPaging.MaxLimit))[0];
        var audit = (await CallAsync("plugin_audit", new() { ["pluginId"] = pluginId, ["limit"] = 1 })).GetProperty("nextCursor").GetString()!;
        var history = (await CallAsync("dr_history", new() { ["cellId"] = DemoCell, ["limit"] = 1 })).GetProperty("nextCursor").GetString()!;

        Assert.Equal(AnotherSearch, await CallFailingAsync("cell_list", new() { ["status"] = "Active", ["cursor"] = cells }));
        Assert.Equal(AnotherSearch, await CallFailingAsync("plugin_list", new() { ["cellId"] = DemoCell, ["cursor"] = plugins }));
        Assert.Equal(AnotherSearch, await CallFailingAsync("catalog_list_modules", new() { ["partnerId"] = "ptnr-nobody", ["cursor"] = modules }));
        Assert.Equal(AnotherSearch, await CallFailingAsync("plugin_audit", new() { ["pluginId"] = "plug-nobody", ["cursor"] = audit }));
        Assert.Equal(AnotherSearch, await CallFailingAsync("dr_history", new() { ["cellId"] = "cell-nobody", ["cursor"] = history }));
    }

    [Fact]
    public async Task ACursor_ComesBackToTheSearchThatMadeIt_EvenWithAnotherPageSize()
    {
        var all = Ids(await WalkAsync("cell_list", [], McpPaging.MaxLimit));
        var first = await CallAsync("cell_list", new() { ["limit"] = 1 });

        var second = await CallAsync("cell_list", new() { ["limit"] = 2, ["cursor"] = first.GetProperty("nextCursor").GetString() });

        Assert.Equal(all.Skip(1).Take(2), Ids(second.GetProperty("items").EnumerateArray()));
    }

    [Fact]
    public async Task AFilterThatMatchesNothing_SaysWhatWasSearched_AndHowToWidenIt()
    {
        var absent = await AStatusNoCellHasAsync();
        var noCells = await CallAsync("cell_list", new() { ["status"] = absent });
        var noPlugins = await CallAsync("plugin_list", new() { ["cellId"] = "cell-nobody" });
        var noModules = await CallAsync("catalog_list_modules", new() { ["partnerId"] = "ptnr-nobody" });

        AssertEmpty(noCells, $"There are no CELLs with status '{absent}'. Omit status to list every CELL.");
        AssertEmpty(noPlugins, "There are no plugins on CELL 'cell-nobody'. Omit cellId to list every plugin.");
        AssertEmpty(noModules, "There are no modules for partner 'ptnr-nobody'. Omit partnerId to list every module.");
    }

    [Theory]
    [MemberData(nameof(EveryListTool))]
    public async Task EveryListTool_DescribesItsPaging_ToAnAgent(string tool)
    {
        var listed = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).Single(t => t.Name == tool);
        var properties = listed.ProtocolTool.InputSchema.GetProperty("properties");

        var limit = properties.GetProperty("limit").GetProperty("description").GetString()!;
        var cursor = properties.GetProperty("cursor").GetProperty("description").GetString()!;

        Assert.Contains($"1 to {McpPaging.MaxLimit}", limit, StringComparison.Ordinal);
        Assert.Contains($"Default {(tool == "dr_history" ? 10 : McpPaging.DefaultLimit)}.", limit, StringComparison.Ordinal);
        Assert.Contains("nextCursor", cursor, StringComparison.Ordinal);
        Assert.Contains("page", listed.Description, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void NoToolReturnsABareList_SoNoneCanGrowWithoutLimit()
    {
        var bare = typeof(CellTools).Assembly.GetTypes()
            .SelectMany(type => type.GetMethods(BindingFlags.Public | BindingFlags.Static | BindingFlags.Instance))
            .Where(method => method.GetCustomAttribute<McpServerToolAttribute>() is not null)
            .Select(method => (Method: method, Returns: Unwrap(method.ReturnType)))
            .Where(tool => IsBareList(tool.Returns))
            .Select(tool => $"{tool.Method.DeclaringType!.Name}.{tool.Method.Name} returns {tool.Returns.Name}")
            .ToList();

        Assert.True(bare.Count == 0, "A tool that lists things returns an McpPage (McpPaging.Page), not the whole list:" + Environment.NewLine + string.Join(Environment.NewLine, bare));
    }

    private static Type Unwrap(Type returnType) =>
        returnType.IsGenericType && returnType.GetGenericTypeDefinition() == typeof(Task<>) ? returnType.GetGenericArguments()[0] : returnType;

    private static bool IsBareList(Type type) =>
        type.IsArray
        || (type != typeof(string) && typeof(System.Collections.IEnumerable).IsAssignableFrom(type) && !typeof(System.Collections.IDictionary).IsAssignableFrom(type));

    private static string Id(JsonElement item) => item.GetProperty("id").GetString()!;

    private static List<string> Ids(IEnumerable<JsonElement> items) => items.Select(Id).ToList();

    private static void AssertEmpty(JsonElement page, string message)
    {
        Assert.Equal(0, page.GetProperty("items").GetArrayLength());
        Assert.False(page.GetProperty("hasMore").GetBoolean());
        Assert.False(page.TryGetProperty("nextCursor", out _));
        Assert.Equal(message, page.GetProperty("message").GetString());
    }

    private async Task<Dictionary<string, object?>> ArgumentsAsync(string tool) => tool switch
    {
        "plugin_audit" => new() { ["pluginId"] = Ids(await WalkAsync("plugin_list", [], McpPaging.MaxLimit))[0] },
        "dr_history" => new() { ["cellId"] = DemoCell },
        // Stage scan always holds at least two modules, so a page of one has a cursor.
        "stage_profile_resolve" => new() { ["cellType"] = "validation-twin", ["stage"] = "scan" },
        _ => [],
    };

    // A seeded plugin has one audit entry and a CELL may have no DR history, so a test that needs a page to follow gives
    // those two lists something to page over, rather than depending on which test ran before it.
    private async Task EnsureEntriesToPageOverAsync()
    {
        var plugin = Ids(await WalkAsync("plugin_list", [], McpPaging.MaxLimit))[0];
        var restart = await demo.Client.CallToolAsync("plugin_restart", new Dictionary<string, object?> { ["pluginId"] = plugin }, cancellationToken: Ct);
        Assert.NotEqual(true, restart.IsError);

        for (var i = 0; i < 2; i++)
        {
            var scheduled = await demo.Client.CallToolAsync("dr_schedule", new Dictionary<string, object?>
            {
                ["cellId"] = DemoCell,
                ["cronExpression"] = "0 2 * * 0",
                ["testProfile"] = "smoke",
            }, cancellationToken: Ct);
            Assert.NotEqual(true, scheduled.IsError);
        }
    }

    // Some status that no demo CELL has, found by asking, so the test doesn't depend on how a status is written in JSON.
    private async Task<string> AStatusNoCellHasAsync()
    {
        foreach (var status in new[] { "Decommissioned", "Decommissioning", "Failed", "Provisioning", "Degraded" })
        {
            if ((await CallAsync("cell_list", new() { ["status"] = status })).GetProperty("total").GetInt32() == 0)
            {
                return status;
            }
        }

        throw new InvalidOperationException("The demo data has a CELL in every status, so there is no empty filter to test.");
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

    private async Task<List<JsonElement>> WalkAsync(string tool, Dictionary<string, object?> arguments, int limit)
    {
        var items = new List<JsonElement>();
        string? cursor = null;
        for (var calls = 0; calls < 1_000; calls++)
        {
            var call = new Dictionary<string, object?>(arguments) { ["limit"] = limit };
            if (cursor is not null)
            {
                call["cursor"] = cursor;
            }

            var page = await CallAsync(tool, call);
            items.AddRange(page.GetProperty("items").EnumerateArray());
            if (!page.GetProperty("hasMore").GetBoolean())
            {
                Assert.False(page.TryGetProperty("nextCursor", out _), "the last page offers no cursor");
                return items;
            }

            cursor = page.GetProperty("nextCursor").GetString();
        }

        throw new InvalidOperationException($"The cursors of {tool} never ended.");
    }

    private static string Text(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));
}
