using Forge.ControlPlane.Tests.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.DependencyInjection;
using ModelContextProtocol;
using ModelContextProtocol.Client;
using ModelContextProtocol.Server;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// MCP authorization end to end, through the SDK's own client: an agent's app role decides
/// which tools it sees and may call. platform.admin gets every tool; operator and Forge.Automation
/// (pipelines) get exactly the read-only ones; a token without a Forge role is refused at the transport.
/// Demo mode signs everyone in as platform.admin.
/// </summary>
public sealed class McpAuthorizationTests
{
    [Fact]
    public async Task PlatformAdmin_SeesEveryTool()
    {
        await using var factory = TestHosts.RealDeployment();
        await using var client = await McpTestClient.ConnectAsync(factory, TestIdentityProvider.CreateToken(ForgeRoles.PlatformAdmin));

        var tools = await client.ListToolsAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(RegisteredToolCount(factory), tools.Count);
    }

    [Theory]
    [InlineData(ForgeRoles.Operator)]
    [InlineData(ForgeRoles.Automation)]
    public async Task ReadOnlyRoles_SeeExactlyTheReadOnlyTools(string role)
    {
        await using var factory = TestHosts.RealDeployment();
        await using var client = await McpTestClient.ConnectAsync(factory, TestIdentityProvider.CreateToken(role));

        var tools = await client.ListToolsAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Contains(tools, t => t.Name == "cell_list");
        Assert.DoesNotContain(tools, t => t.Name == "cell_delete");
        Assert.All(tools, t => Assert.True(t.ProtocolTool.Annotations?.ReadOnlyHint, t.Name));
        Assert.Equal(RegisteredReadOnlyToolCount(factory), tools.Count);
    }

    [Fact]
    public async Task CallerWithoutAForgeRole_IsRefusedAtTheTransport()
    {
        await using var factory = TestHosts.RealDeployment();

        var refusal = await Assert.ThrowsAsync<HttpRequestException>(() =>
            McpTestClient.ConnectAsync(factory, TestIdentityProvider.CreateToken()));

        Assert.Contains("403", refusal.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(ForgeRoles.Operator)]
    [InlineData(ForgeRoles.Automation)]
    public async Task ReadOnlyRoles_AreRefusedAToolThatChangesState(string role)
    {
        await using var factory = TestHosts.RealDeployment();
        await using var client = await McpTestClient.ConnectAsync(factory, TestIdentityProvider.CreateToken(role));

        var refusal = await Assert.ThrowsAsync<McpProtocolException>(async () =>
            await client.CallToolAsync(
                "cell_delete",
                new Dictionary<string, object?> { ["cellId"] = "cell-test-01" },
                cancellationToken: TestContext.Current.CancellationToken));

        Assert.Contains("Access forbidden", refusal.Message);
    }

    [Fact]
    public async Task DemoMode_ShowsEveryTool()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        await using var client = await McpTestClient.ConnectAsync(factory, token: null);

        var tools = await client.ListToolsAsync(cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(RegisteredToolCount(factory), tools.Count);
    }

    private static int RegisteredToolCount(WebApplicationFactory<Program> factory) =>
        factory.Services.GetServices<McpServerTool>().Count();

    private static int RegisteredReadOnlyToolCount(WebApplicationFactory<Program> factory) =>
        factory.Services.GetServices<McpServerTool>().Count(t => t.ProtocolTool.Annotations?.ReadOnlyHint == true);
}
