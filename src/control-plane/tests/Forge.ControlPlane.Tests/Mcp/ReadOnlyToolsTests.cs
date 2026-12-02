using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.Extensions.DependencyInjection;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// An MCP tool that says it is read-only must be. Agent hosts run those without asking for confirmation, and any
/// operator may call them, so a "read" that stamps a CELL, overwrites a manifest or stores a score is a change nobody
/// approved. This calls every tool annotated read-only, with real ids from the demo data,
/// through the real MCP endpoint, and checks that what the services store is identical afterwards.
/// </summary>
public sealed class ReadOnlyToolsTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task EveryReadOnlyTool_RunsWithoutChangingAnythingTheServicesStore()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        await using var client = await McpTestClient.ConnectAsync(factory, token: null);
        var services = factory.Services;
        var scenario = DemoScenarios.All(DateTimeOffset.UtcNow).First(s => s.Id == "default");

        var cell = scenario.Cells[0];
        var catalog = services.GetRequiredService<ICatalogService>();
        var scanCatalog = services.GetRequiredService<IScanCatalogService>();
        var samples = new Dictionary<string, object?>
        {
            ["cellId"] = cell.Id,
            ["customerId"] = cell.CustomerId,
            ["region"] = cell.Region,
            ["pluginId"] = scenario.Plugins[0].Id,
            // A succeeded operation with no stored score: the case a confidence read used to fill in and store.
            ["operationId"] = scenario.Operations.First(o => o.Status == OperationStatus.Succeeded && o.ConfidenceResult is null).Id,
            ["manifestId"] = scenario.Manifests[0].Id,
            ["manifestIdA"] = scenario.Manifests[0].Id,
            ["manifestIdB"] = scenario.Manifests[^1].Id,
            ["sessionId"] = scenario.Sessions[0].Id,
            ["partnerId"] = (await catalog.ListPartnersAsync(Ct)).First().Id,
            ["moduleId"] = (await catalog.ListModulesAsync(ct: Ct)).First().Id,
            // A scan module, from the scan catalog (the id above is a partner's capability module), and a CELL type, for the scan tools.
            ["scanModuleId"] = scanCatalog.Modules[0].Id,
            ["cellType"] = ScanCellTypes.ValidationTwin,
            // A stage module (the stage catalog holds the scan modules too), a stage and a scenario, for the stage and scenario tools.
            ["stageModuleId"] = services.GetRequiredService<IStageModuleCatalogService>().Modules[0].Id,
            ["stage"] = ScoreStages.Scan,
            ["scenarioId"] = (await services.GetRequiredService<IScenarioService>().ListAsync(Ct))[0].Id,
            ["incidentId"] = "INC-READ-ONLY-1",
            ["subscriptionId"] = "00000000-0000-0000-0000-000000000000",
            ["resourceId"] = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-demo/providers/Microsoft.Compute/virtualMachines/vm1",
        };

        var readOnlyTools = (await client.ListToolsAsync(cancellationToken: Ct))
            .Where(tool => tool.ProtocolTool.Annotations?.ReadOnlyHint == true)
            .ToList();
        // The filter above matching nothing would make the rest of the test pass for the wrong reason.
        Assert.True(readOnlyTools.Count >= 20, $"Only {readOnlyTools.Count} read-only tools were found.");

        var before = await SnapshotAsync(services, scenario);
        var failures = new List<string>();
        foreach (var tool in readOnlyTools)
        {
            var response = await client.CallToolAsync(tool.Name, ArgumentsFor(tool, samples), cancellationToken: Ct);
            if (response.IsError == true)
            {
                failures.Add($"{tool.Name}: {Text(response)}");
            }
        }

        // Each tool really ran, so "unchanged" below means something.
        Assert.Empty(failures);
        Assert.Equal(before, await SnapshotAsync(services, scenario));
    }

    [Fact]
    public async Task CellAssessHealth_RecordsWhatCellHealthLeavesAlone()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        await using var client = await McpTestClient.ConnectAsync(factory, token: null);
        var cells = factory.Services.GetRequiredService<ICellService>();
        var created = await cells.CreateAsync("cust-contoso", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var arguments = new Dictionary<string, object?> { ["cellId"] = created.Id };

        var read = await client.CallToolAsync("cell_health", arguments, cancellationToken: Ct);
        Assert.NotEqual(true, read.IsError);
        Assert.Equal(created, await cells.GetByIdAsync(created.Id, Ct));

        var assessed = await client.CallToolAsync("cell_assess_health", arguments, cancellationToken: Ct);
        Assert.NotEqual(true, assessed.IsError);
        var stored = await cells.GetByIdAsync(created.Id, Ct);
        Assert.NotNull(stored!.HealthScore);
        Assert.NotNull(stored.LastHealthCheck);
    }

    private static Dictionary<string, object?> ArgumentsFor(McpClientTool tool, Dictionary<string, object?> samples)
    {
        var required = tool.ProtocolTool.InputSchema.TryGetProperty("required", out var names)
            ? names.EnumerateArray().Select(name => name.GetString()!).ToList()
            : [];
        var arguments = new Dictionary<string, object?>();
        foreach (var name in required)
        {
            Assert.True(
                samples.TryGetValue(name, out var value),
                $"Read-only tool '{tool.Name}' needs a sample value for '{name}': add it to the samples in ReadOnlyToolsTests.");
            arguments[name] = value;
        }

        return arguments;
    }

    // Everything the read-only tools could plausibly write to, read back through the services' own interfaces.
    private static async Task<string> SnapshotAsync(IServiceProvider services, DemoScenario scenario)
    {
        var plugins = services.GetRequiredService<IPluginService>();
        var manifests = services.GetRequiredService<IManifestService>();
        var catalog = services.GetRequiredService<ICatalogService>();
        var pluginList = (await plugins.ListAsync(ct: Ct)).ToList();

        var state = new
        {
            cells = await services.GetRequiredService<ICellService>().ListAsync(ct: Ct),
            customers = await services.GetRequiredService<ICustomerService>().ListAsync(Ct),
            operations = await services.GetRequiredService<IDrValidationService>().ListAllAsync(ct: Ct),
            plugins = pluginList,
            pluginAudit = await Task.WhenAll(pluginList.Select(async p => await plugins.AuditAsync(p.Id, Ct))),
            sessions = await services.GetRequiredService<IRecoveryService>().ListAllAsync(Ct),
            manifests = await Task.WhenAll(scenario.Manifests.Select(m => manifests.GetByIdAsync(m.Id, Ct))),
            partners = await catalog.ListPartnersAsync(Ct),
            modules = await catalog.ListModulesAsync(ct: Ct),
            scanModules = services.GetRequiredService<IScanCatalogService>().Modules,
        };
        return JsonSerializer.Serialize(state);
    }

    private static string Text(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));
}
