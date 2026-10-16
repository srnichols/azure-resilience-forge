using System.Text.Json;
using Forge.ControlPlane.Mcp;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using ModelContextProtocol;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// What an agent is told when a tool call fails (Batch 10b-2 / arch-review finding A-8). The SDK answers every
/// exception with "An error occurred invoking 'x'.", which gives a model nothing to correct. A service's deliberate
/// refusal now comes back as a tool error that starts with a stable code (<c>NOT_FOUND: Cell 'x' not found.</c>);
/// anything else keeps the SDK's generic text, so an exception's own words, which can carry endpoints, never reach
/// the agent. These tests call the tools through the real MCP endpoint of one demo host that the tests share.
/// </summary>
public sealed class McpErrorContractTests(McpErrorContractTests.DemoHost demo) : IClassFixture<McpErrorContractTests.DemoHost>
{
    private const string DemoCell = "cell-con-eus-01";

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Theory]
    [InlineData("cell_get", "cellId", "cell-nobody", "Cell 'cell-nobody' not found.")]
    [InlineData("cell_health", "cellId", "cell-nobody", "Cell 'cell-nobody' not found.")]
    [InlineData("customer_get", "customerId", "cust-nobody", "Customer 'cust-nobody' not found.")]
    [InlineData("manifest_get", "manifestId", "mfst-nobody", "Manifest 'mfst-nobody' not found.")]
    [InlineData("plugin_health", "pluginId", "plg-nobody", "Plugin 'plg-nobody' not found.")]
    [InlineData("recovery_status", "sessionId", "rcv-nobody", "Recovery session 'rcv-nobody' not found.")]
    [InlineData("dr_status", "operationId", "op-nobody", "Operation 'op-nobody' not found.")]
    [InlineData("dr_confidence", "operationId", "op-nobody", "Operation 'op-nobody' not found.")]
    [InlineData("catalog_get_partner", "partnerId", "ptnr-nobody", "Partner 'ptnr-nobody' not found.")]
    [InlineData("catalog_get_module", "moduleId", "mod-nobody", "Module 'mod-nobody' not found.")]
    public async Task ALookupOfSomethingThatDoesntExist_IsANotFoundError(string tool, string argument, string id, string reason)
    {
        var response = await demo.Client.CallToolAsync(tool, new Dictionary<string, object?> { [argument] = id }, cancellationToken: Ct);

        Assert.True(response.IsError);
        Assert.Equal($"NOT_FOUND: {reason}", Text(response));
        // A refusal is the answer working as designed, so it is a warning and not an error.
        Assert.Contains(demo.Logs.Entries, e => e is { Level: LogLevel.Warning, Category: "Forge.ControlPlane.Mcp.ToolErrors" } && e.Message.Contains(tool, StringComparison.Ordinal));
        Assert.DoesNotContain(demo.Logs.Entries, e => e.Level >= LogLevel.Error);
    }

    [Fact]
    public async Task AnArgumentTheServiceRejects_IsAValidationError()
    {
        var response = await demo.Client.CallToolAsync("customer_create", NewCustomer("Alpine Ski House", tier: "platinum"), cancellationToken: Ct);

        Assert.True(response.IsError);
        Assert.Equal("VALIDATION: Invalid recovery tier: 'platinum'. Valid values: Bronze, Silver, Gold.", Text(response));
    }

    [Fact]
    public async Task AValueThatCantBeBoundToAParameter_IsAValidationError_WithoutTheTypesName()
    {
        var response = await demo.Client.CallToolAsync("cell_create", new Dictionary<string, object?>
        {
            ["customerId"] = "cust-contoso",
            ["region"] = "eastus2",
            ["type"] = "NoSuchCellType",
            ["size"] = "standard",
        }, cancellationToken: Ct);

        Assert.True(response.IsError);
        var text = Text(response);
        Assert.StartsWith("VALIDATION: The arguments for 'cell_create' don't match its input schema", text, StringComparison.Ordinal);
        Assert.DoesNotContain("CellType", text, StringComparison.Ordinal);
        Assert.DoesNotContain("System.", text, StringComparison.Ordinal);
    }

    [Fact]
    public async Task ADuplicate_IsAConflictError()
    {
        var customer = NewCustomer("Tailspin Toys");
        var first = await demo.Client.CallToolAsync("customer_create", customer, cancellationToken: Ct);
        Assert.NotEqual(true, first.IsError);

        var second = await demo.Client.CallToolAsync("customer_create", customer, cancellationToken: Ct);

        Assert.True(second.IsError);
        Assert.Equal("CONFLICT: Customer with name 'Tailspin Toys' already exists.", Text(second));
    }

    [Fact]
    public async Task AScoreThatDoesntExistYet_IsABusinessRuleError()
    {
        var scheduled = await demo.Client.CallToolAsync("dr_schedule", new Dictionary<string, object?>
        {
            ["cellId"] = DemoCell,
            ["cronExpression"] = "0 2 * * 0",
            ["testProfile"] = "smoke",
        }, cancellationToken: Ct);
        Assert.NotEqual(true, scheduled.IsError);
        using var operation = JsonDocument.Parse(Text(scheduled));
        var operationId = operation.RootElement.GetProperty("id").GetString()!;

        var response = await demo.Client.CallToolAsync("dr_confidence", new Dictionary<string, object?> { ["operationId"] = operationId }, cancellationToken: Ct);

        Assert.True(response.IsError);
        Assert.StartsWith($"BUSINESS_RULE: Operation '{operationId}' has no confidence score", Text(response), StringComparison.Ordinal);
    }

    [Fact]
    public async Task AnUnexpectedFailure_KeepsTheSdksGenericText_AndLogsTheException()
    {
        var catalog = new Mock<ICatalogService>();
        catalog.Setup(c => c.ListPartnersAsync(It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Cosmos DB account cosmos-forge-dev rejected the request"));
        var logs = new CapturedLogs();
        await using var factory = TestHosts.Create("Staging", demoMode: true).WithWebHostBuilder(builder =>
        {
            builder.ConfigureLogging(logging => logging.AddProvider(logs));
            builder.ConfigureTestServices(services => services.AddSingleton(catalog.Object));
        });
        await using var client = await McpTestClient.ConnectAsync(factory, token: null);

        var response = await client.CallToolAsync("catalog_list_partners", cancellationToken: Ct);

        Assert.True(response.IsError);
        var text = Text(response);
        Assert.StartsWith("An error occurred invoking 'catalog_list_partners'", text, StringComparison.Ordinal);
        Assert.DoesNotContain("cosmos-forge-dev", text, StringComparison.Ordinal);
        Assert.Contains(logs.Entries, e => e.Level == LogLevel.Error && e.Message.Contains("catalog_list_partners", StringComparison.Ordinal));
    }

    [Fact]
    public void ARefusal_IsReportedWithItsOwnMessage_AndItsCode()
    {
        var error = McpErrorFilter.Describe(new BusinessRuleException("Region 'eastus' has no capacity."), "cell_create")!.Value;

        Assert.Equal("BUSINESS_RULE", error.Code);
        Assert.Equal("Region 'eastus' has no capacity.", error.Message);
    }

    [Fact]
    public void ABindingFailure_IsReportedWithoutTheExceptionsOwnText()
    {
        var binding = new JsonException("The JSON value could not be converted to Forge.ControlPlane.Models.CellType. Path: $.type");

        var error = McpErrorFilter.Describe(binding, "cell_create")!.Value;

        Assert.Equal("VALIDATION", error.Code);
        Assert.Contains("'cell_create'", error.Message, StringComparison.Ordinal);
        Assert.DoesNotContain("Forge.ControlPlane", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Anything_ThatIsntADeliberateRefusal_IsLeftToTheSdk()
    {
        Exception[] others =
        [
            new InvalidOperationException("Cosmos said no."),
            new System.Collections.Generic.KeyNotFoundException("The given key was not present."),
            new HttpRequestException("connection refused"),
            new OperationCanceledException(),
            new McpProtocolException("Access forbidden: this tool requires a role.", McpErrorCode.InvalidRequest),
        ];

        Assert.All(others, other => Assert.Null(McpErrorFilter.Describe(other, "cell_list")));
    }

    private static Dictionary<string, object?> NewCustomer(string name, string tier = "gold") => new()
    {
        ["name"] = name,
        ["tier"] = tier,
        ["dataResidency"] = "us",
        ["deploymentModel"] = "saas-managed",
        ["ownerUpn"] = "ops@example.com",
    };

    private static string Text(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));

    /// <summary>One demo host and one connected MCP client, shared by the tests that only need a place to call tools.</summary>
    public sealed class DemoHost : IAsyncLifetime
    {
        private WebApplicationFactory<Program>? _factory;

        internal CapturedLogs Logs { get; } = new();

        public McpClient Client { get; private set; } = null!;

        public IServiceProvider Services => _factory!.Services;

        public async ValueTask InitializeAsync()
        {
            _factory = TestHosts.Create("Staging", demoMode: true)
                .WithWebHostBuilder(builder => builder.ConfigureLogging(logging => logging.AddProvider(Logs)));
            Client = await McpTestClient.ConnectAsync(_factory, token: null);
        }

        public async ValueTask DisposeAsync()
        {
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
}
