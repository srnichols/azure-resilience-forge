using System.Text.Json;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.Extensions.DependencyInjection;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// The workflows through the real MCP endpoint, in demo mode with its seeded scenario: the services and
/// loggers they use come from DI rather than from the caller, and the incident-response and DR-drill
/// workflows succeed on the demo's own customer and CELL.
/// </summary>
public sealed class McpWorkflowTests
{
    private const string DemoCustomer = "cust-contoso";
    private const string DemoCell = "cell-con-eus-01";

    [Fact]
    public async Task ToolInputs_LeaveOutTheServicesTheToolsUse()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);

        var leaked = factory.Services.GetServices<McpServerTool>()
            .SelectMany(tool => InputNames(tool).Where(IsInjected).Select(input => $"{tool.ProtocolTool.Name}.{input}"));

        Assert.Empty(leaked);
    }

    [Fact]
    public async Task IncidentResponse_SucceedsForTheDemoCustomer()
    {
        var result = await CallWorkflowAsync("workflow_incident_response", new()
        {
            ["incidentId"] = "INC-TEST-1",
            ["customerId"] = DemoCustomer,
            ["region"] = "eastus2",
        });

        Assert.Equal("succeeded", result.GetProperty("status").GetString());
    }

    [Fact]
    public async Task DrDrill_SucceedsWithItsDefaultProfile()
    {
        var result = await CallWorkflowAsync("workflow_dr_drill", new()
        {
            ["cellId"] = DemoCell,
            ["region"] = "eastus2",
            ["customerId"] = DemoCustomer,
        });

        Assert.Equal("succeeded", result.GetProperty("status").GetString());
    }

    private static async Task<JsonElement> CallWorkflowAsync(string workflow, Dictionary<string, object?> arguments)
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        await using var client = await McpTestClient.ConnectAsync(factory, token: null);

        var response = await client.CallToolAsync(workflow, arguments, cancellationToken: TestContext.Current.CancellationToken);

        Assert.NotEqual(true, response.IsError);
        var text = Assert.IsType<TextContentBlock>(Assert.Single(response.Content)).Text;
        using var json = JsonDocument.Parse(text);
        var root = json.RootElement.Clone();
        Assert.True(root.TryGetProperty("errorMessage", out var error) is false || error.ValueKind == JsonValueKind.Null, text);
        return root;
    }

    private static IEnumerable<string> InputNames(McpServerTool tool) =>
        tool.ProtocolTool.InputSchema.TryGetProperty("properties", out var properties)
            ? properties.EnumerateObject().Select(p => p.Name)
            : [];

    private static bool IsInjected(string input) =>
        input is "logger" or "eventHub" or "timeProvider" or "registeredTools"
        || input.EndsWith("Service", StringComparison.Ordinal);
}
