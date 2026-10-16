using Forge.ControlPlane.Mcp;
using Microsoft.AspNetCore.Authorization;
using Microsoft.Extensions.DependencyInjection;
using ModelContextProtocol.Server;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// Every Forge MCP tool tells agents whether it changes state (MCP tool annotations), and its
/// authorization follows from that (ADR-018): reading needs operator, platform.admin or
/// Forge.Automation (pipelines); changing state needs platform.admin, the same rule as the GraphQL
/// mutations.
/// </summary>
public sealed class McpToolPolicyTests
{
    private static readonly IReadOnlyList<McpServerTool> Tools = RegisteredTools();

    [Fact]
    public void EveryTool_DeclaresWhetherItChangesState()
    {
        var undeclared = Tools
            .Where(t => t.ProtocolTool.Annotations is not { } hints
                || (hints.ReadOnlyHint != true && hints.DestructiveHint is null))
            .Select(Name);

        Assert.Empty(undeclared);
    }

    [Fact]
    public void EveryTool_NeedsARoleThatMayRead()
    {
        var unguarded = Tools
            .Where(t => !RoleRequirements(t).Any(roles =>
                roles.SetEquals([ForgeRoles.Operator, ForgeRoles.PlatformAdmin, ForgeRoles.Automation])))
            .Select(Name);

        Assert.Empty(unguarded);
    }

    [Fact]
    public void ToolsThatChangeState_NeedPlatformAdmin()
    {
        var unguarded = Tools
            .Where(t => t.ProtocolTool.Annotations?.ReadOnlyHint != true)
            .Where(t => !RoleRequirements(t).Any(roles => roles.SetEquals([ForgeRoles.PlatformAdmin])))
            .Select(Name);

        Assert.Empty(unguarded);
    }

    [Fact]
    public void ReadOnlyTools_AreOpenToOperators()
    {
        var adminOnly = Tools
            .Where(t => t.ProtocolTool.Annotations?.ReadOnlyHint == true)
            .Where(t => RoleRequirements(t).Any(roles => roles.SetEquals([ForgeRoles.PlatformAdmin])))
            .Select(Name);

        Assert.Empty(adminOnly);
    }

    [Theory]
    [InlineData("cell_delete", true)]
    [InlineData("customer_update", true)]
    [InlineData("plugin_restart", true)]
    [InlineData("catalog_suspend_partner", true)]
    [InlineData("workflow_drift_remediation", true)]
    [InlineData("cell_create", false)]
    [InlineData("dr_trigger", false)]
    [InlineData("recovery_activate_cleanroom", false)]
    [InlineData("workflow_full_onboarding", false)]
    public void DestructiveHint_MatchesWhatTheToolDoes(string toolName, bool destructive)
    {
        var tool = Assert.Single(Tools, t => Name(t) == toolName);

        Assert.Equal(destructive, tool.ProtocolTool.Annotations?.DestructiveHint);
    }

    private static string Name(McpServerTool tool) => tool.ProtocolTool.Name;

    private static IEnumerable<HashSet<string>> RoleRequirements(McpServerTool tool) =>
        tool.Metadata.OfType<IAuthorizeData>()
            .Where(rule => !string.IsNullOrEmpty(rule.Roles))
            .Select(rule => rule.Roles!.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries).ToHashSet());

    private static List<McpServerTool> RegisteredTools()
    {
        var services = new ServiceCollection();
        services.AddLogging();
        services.AddMcpServer().WithForgeTools();
        using var provider = services.BuildServiceProvider();
        return provider.GetServices<McpServerTool>().ToList();
    }
}
