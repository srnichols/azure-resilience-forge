using System.Reflection;
using Forge.ControlPlane.Mcp.Tools;
using ModelContextProtocol.Server;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// platform_capabilities is how agents learn the tool catalog, so it must count what is
/// registered rather than a hand-maintained list (which once reported 33 of 50 tools).
/// </summary>
public class PlatformCapabilitiesTests
{
    private static McpServerTool ToolNamed(string name) =>
        McpServerTool.Create(() => "ok", new McpServerToolCreateOptions { Name = name });

    private static PlatformCapabilities DescribeTools(IEnumerable<string> toolNames) =>
        PlatformTools.GetPlatformCapabilities(toolNames.Select(ToolNamed).ToList());

    [Fact]
    public void GroupsRegisteredToolsByDomainPrefix()
    {
        var capabilities = DescribeTools(["cell_list", "cell_get", "workflow_dr_drill", "platform_capabilities"]);

        var toolCounts = capabilities.ToolDomains.ToDictionary(d => d.Domain, d => d.ToolCount);
        Assert.Equal(new Dictionary<string, int> { ["cell"] = 2, ["workflow"] = 1, ["platform"] = 1 }, toolCounts);
        Assert.Equal(4, capabilities.TotalTools);
    }

    [Fact]
    public void ReportsDomainsThatHaveNoDescription()
    {
        var capabilities = DescribeTools(["newdomain_action"]);

        var domain = Assert.Single(capabilities.ToolDomains);
        Assert.Equal("newdomain", domain.Domain);
        Assert.Equal(1, domain.ToolCount);
        Assert.Null(domain.Description);
    }

    [Fact]
    public void EveryForgeToolDomainHasADescription()
    {
        var forgeToolNames = typeof(PlatformTools).Assembly.GetTypes()
            .SelectMany(type => type.GetMethods(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance))
            .Select(method => method.GetCustomAttribute<McpServerToolAttribute>()?.Name)
            .OfType<string>()
            .ToList();

        var capabilities = DescribeTools(forgeToolNames);

        Assert.Contains("platform_capabilities", forgeToolNames);
        Assert.Equal(forgeToolNames.Count, capabilities.TotalTools);
        Assert.Empty(capabilities.ToolDomains.Where(d => d.Description is null).Select(d => d.Domain));
    }
}
