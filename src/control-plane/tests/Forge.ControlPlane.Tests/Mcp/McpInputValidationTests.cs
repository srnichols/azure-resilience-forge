using System.Text.Json;
using Forge.ControlPlane.Mcp;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// What an agent is told when it gives a tool input the platform can't use.
/// <c>mcp.instructions.md</c> promises that input is validated at the tool boundary, but no tool did: a region
/// called "mars" was given capacity, a size could be any text, and a CELL could be created for a customer that
/// doesn't exist. Each of those is now a tool error that says what was wrong, through the real MCP endpoint on the
/// demo host the tests share.
/// </summary>
public sealed class McpInputValidationTests(McpErrorContractTests.DemoHost demo) : IClassFixture<McpErrorContractTests.DemoHost>
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Theory]
    [InlineData("mars")]
    [InlineData("westus")] // an Azure region, but not one a CELL can be placed in
    [InlineData("east us 2")]
    public async Task CellCreate_RefusesARegionThatIsNotListed(string region)
    {
        var text = await CallFailingAsync("cell_create", CellArguments(region: region));

        Assert.Equal($"VALIDATION: Unknown region '{region}'. Valid values: {CellRegions.Names}.", text);
    }

    [Fact]
    public async Task CellCreate_RefusesASizeThatIsNotListed()
    {
        var text = await CallFailingAsync("cell_create", CellArguments(size: "huge"));

        Assert.Equal("VALIDATION: Unknown CELL size 'huge'. Valid values: standard, large, xlarge.", text);
    }

    [Fact]
    public async Task CellCreate_RefusesATypeThatNamesNoMember()
    {
        // The SDK binds a number to any CellType value, or refuses to bind it; either way the agent is told it's invalid.
        var text = await CallFailingAsync("cell_create", CellArguments(type: 99));

        Assert.StartsWith("VALIDATION: ", text, StringComparison.Ordinal);
        Assert.DoesNotContain("System.", text, StringComparison.Ordinal);
    }

    [Fact]
    public async Task CellCreate_ForACustomerThatDoesntExist_IsNotFound_ThroughTheDeployedWiring()
    {
        var text = await CallFailingAsync("cell_create", CellArguments(customerId: "cust-nobody"));

        Assert.Equal("NOT_FOUND: Customer 'cust-nobody' not found.", text);
    }

    [Fact]
    public async Task CellCreate_AcceptsARegionAndSizeInAnyCase_AndStoresThemInLowerCase()
    {
        var response = await demo.Client.CallToolAsync("cell_create", CellArguments(region: "EastUS2", size: "Standard"), cancellationToken: Ct);

        Assert.NotEqual(true, response.IsError);
        using var cell = JsonDocument.Parse(Text(response));
        Assert.Equal("eastus2", cell.RootElement.GetProperty("region").GetString());
        Assert.Equal("standard", cell.RootElement.GetProperty("size").GetString());
        var cleanup = await demo.Client.CallToolAsync("cell_delete", new Dictionary<string, object?> { ["cellId"] = cell.RootElement.GetProperty("id").GetString() }, cancellationToken: Ct);
        Assert.NotEqual(true, cleanup.IsError);
    }

    [Fact]
    public async Task CellAssign_RefusesAnUnknownRegion_AndACustomerThatDoesntExist()
    {
        var region = await CallFailingAsync("cell_assign", new() { ["customerId"] = "cust-contoso", ["region"] = "mars", ["tier"] = "gold" });
        var customer = await CallFailingAsync("cell_assign", new() { ["customerId"] = "cust-nobody", ["region"] = "eastus2", ["tier"] = "gold" });

        Assert.Equal($"VALIDATION: Unknown region 'mars'. Valid values: {CellRegions.Names}.", region);
        Assert.Equal("NOT_FOUND: Customer 'cust-nobody' not found.", customer);
    }

    [Fact]
    public async Task CellCapacity_OfARegionThatIsNotListed_IsRefused_AndOfAListedOneIsAnswered()
    {
        var refused = await CallFailingAsync("cell_capacity", new() { ["region"] = "mars" });
        var answered = await demo.Client.CallToolAsync("cell_capacity", new Dictionary<string, object?> { ["region"] = "WestEurope" }, cancellationToken: Ct);

        Assert.Equal($"VALIDATION: Unknown region 'mars'. Valid values: {CellRegions.Names}.", refused);
        Assert.NotEqual(true, answered.IsError);
        using var capacity = JsonDocument.Parse(Text(answered));
        Assert.Equal("westeurope", capacity.RootElement.GetProperty("region").GetString());
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-5)]
    [InlineData(1_000)]
    public async Task DrHistory_RefusesALimitOutsideTheRange(int limit)
    {
        var text = await CallFailingAsync("dr_history", new() { ["cellId"] = "cell-con-eus-01", ["limit"] = limit });

        Assert.Equal("VALIDATION: limit must be between 1 and 100.", text);
    }

    [Fact]
    public async Task CustomerCreate_WithABlankName_SaysWhichArgumentIsMissing()
    {
        // The service's own guard clause refuses it, in the framework's wording, which names no argument without its suffix.
        var text = await CallFailingAsync("customer_create", new()
        {
            ["name"] = "  ",
            ["tier"] = "gold",
            ["dataResidency"] = "us",
            ["deploymentModel"] = "saas-managed",
            ["ownerUpn"] = "ops@example.com",
        });

        Assert.Equal("VALIDATION: name is required.", text);
    }

    [Fact]
    public async Task AToolCalledWithoutARequiredArgument_SaysWhichOneIsMissing()
    {
        // The tool's schema doesn't allow null for it, so McpArgumentGuard answers (McpNullArgumentTests covers every tool).
        var text = await CallFailingAsync("cell_get", new());

        Assert.Equal("VALIDATION: cellId is required.", text);
    }

    [Fact]
    public async Task DrSchedule_ForACellThatDoesntExist_IsNotFound()
    {
        var text = await CallFailingAsync("dr_schedule", new() { ["cellId"] = "cell-nobody", ["cronExpression"] = "0 2 * * 0", ["testProfile"] = "smoke" });

        Assert.Equal("NOT_FOUND: Cell 'cell-nobody' not found.", text);
    }

    [Fact]
    public async Task AnArgumentOverTheLimit_IsRefusedBeforeAnyToolSeesIt()
    {
        var oversize = new string('x', McpArgumentGuard.MaxTextLength + 1);

        var text = await CallFailingAsync("customer_create", new()
        {
            ["name"] = oversize,
            ["tier"] = "gold",
            ["dataResidency"] = "us",
            ["deploymentModel"] = "saas-managed",
            ["ownerUpn"] = "ops@example.com",
        });

        Assert.Equal(
            FormattableString.Invariant($"VALIDATION: The argument 'name' of 'customer_create' is too long ({oversize.Length:N0} characters; the most is {McpArgumentGuard.MaxTextLength:N0})."),
            text);
        // Nothing was created: the customer list is as it was seeded.
        var customers = await demo.Client.CallToolAsync("customer_list", cancellationToken: Ct);
        Assert.DoesNotContain("xxxxxxxxxx", Text(customers), StringComparison.Ordinal);
    }

    [Fact]
    public async Task ToolDescriptions_OfferTheRegionsSizesAndLimitTheServiceAccepts()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(t => t.Name);

        foreach (var (tool, parameter) in new[] { ("cell_create", "region"), ("cell_assign", "region"), ("cell_capacity", "region"), ("workflow_full_onboarding", "region"), ("workflow_dr_drill", "region"), ("workflow_incident_response", "region") })
        {
            var description = Describe(tools[tool], parameter);
            Assert.All(CellRegions.All, region => Assert.Contains(region, description, StringComparison.Ordinal));
        }

        var size = Describe(tools["cell_create"], "size");
        Assert.All(new[] { CellSizes.Standard, CellSizes.Large, CellSizes.XLarge }, name => Assert.Contains(name, size, StringComparison.Ordinal));
        Assert.Contains(IDrValidationService.MaxHistoryLimit.ToString(System.Globalization.CultureInfo.InvariantCulture), Describe(tools["dr_history"], "limit"), StringComparison.Ordinal);
    }

    [Fact]
    public async Task ScanToolDescriptions_OfferTheCellTypesModesPrioritiesClassesAndStatusesTheScanServiceAccepts()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(t => t.Name);

        Assert.All(ScanCellTypes.All, cellType => Assert.Contains(cellType, Describe(tools["scan_profile_resolve"], "cellType"), StringComparison.Ordinal));
        Assert.All(ScanModes.All, mode => Assert.Contains(mode, tools["scan_profile_resolve"].Description, StringComparison.Ordinal));
        Assert.All(ScanPriorities.All, priority => Assert.Contains(priority, Describe(tools["scan_module_list"], "priority"), StringComparison.Ordinal));
        Assert.All(ScanModuleClasses.All, moduleClass => Assert.Contains(moduleClass, Describe(tools["scan_module_list"], "moduleClass"), StringComparison.Ordinal));
        Assert.All(ScanModuleStatuses.All, status => Assert.Contains(status, Describe(tools["scan_module_list"], "status"), StringComparison.Ordinal));

        // What a description offers, the tool takes: a value in the list that the service would refuse is a description that lies.
        var refused = new List<string>();
        foreach (var cellType in ScanCellTypes.All)
        {
            await CallAsync("scan_profile_resolve", new() { ["cellType"] = cellType }, refused);
        }

        foreach (var (argument, values) in new (string Argument, IReadOnlyList<string> Values)[] { ("priority", ScanPriorities.All), ("moduleClass", ScanModuleClasses.All), ("status", ScanModuleStatuses.All) })
        {
            foreach (var value in values)
            {
                await CallAsync("scan_module_list", new() { [argument] = value }, refused);
            }
        }

        Assert.Empty(refused);
    }

    [Fact]
    public async Task EveryServiceRule_IsEnforcedByTheDeployedWiring_NotOnlyByTheServiceInIsolation()
    {
        // The services take their collaborators optionally, so a unit test can build one alone; the app must supply them.
        var manifests = demo.Services.GetRequiredService<IManifestService>();
        var plugins = demo.Services.GetRequiredService<IPluginService>();

        await Assert.ThrowsAsync<NotFoundException>(() => manifests.CreateAsync("cust-nobody", "Plan", "recovery:\n  mode: basic", Ct));
        await Assert.ThrowsAsync<NotFoundException>(() => manifests.CreateFromTemplateAsync("tmpl-basic", "cust-nobody", Ct));
        await Assert.ThrowsAsync<NotFoundException>(() => plugins.RegisterAsync("cell-nobody", "litware", PluginStage.Scan, Ct));
    }

    private static Dictionary<string, object?> CellArguments(string customerId = "cust-contoso", string region = "eastus2", object? type = null, string size = "standard") => new()
    {
        ["customerId"] = customerId,
        ["region"] = region,
        ["type"] = type ?? "ValidationTwin",
        ["size"] = size,
    };

    private async Task<string> CallFailingAsync(string tool, Dictionary<string, object?> arguments)
    {
        var response = await demo.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);

        Assert.True(response.IsError, $"{tool} should have failed, and answered: {Text(response)}");
        return Text(response);
    }

    private async Task CallAsync(string tool, Dictionary<string, object?> arguments, List<string> refused)
    {
        var response = await demo.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);

        if (response.IsError == true)
        {
            refused.Add($"{tool}({string.Join(", ", arguments.Select(argument => $"{argument.Key}={argument.Value}"))}): {Text(response)}");
        }
    }

    private static string Describe(McpClientTool tool, string parameter) =>
        tool.ProtocolTool.InputSchema.GetProperty("properties").GetProperty(parameter).GetProperty("description").GetString()!;

    private static string Text(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));
}
