using Bunit;
using Forge.ControlPlane.Pages;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>Verifies DeploymentStatus.razor renders its sample deployments (demo mode only).</summary>
public class DeploymentStatusPageTests : PageTestBase
{
    public DeploymentStatusPageTests()
    {
        Services.AddSingleton(Options.Create(new ForgeOptions { DemoMode = true }));
    }

    [Fact]
    public void DeploymentStatus_RendersWithoutError()
    {
        var cut = Render<DeploymentStatus>();

        cut.MarkupMatches(cut.Markup);
        Assert.Contains("Deployment Status", cut.Markup);
    }

    [Fact]
    public void DeploymentStatus_ShowsDeploymentGrid()
    {
        var cut = Render<DeploymentStatus>();

        // Should contain seed deployment data
        Assert.Contains("Control Plane", cut.Markup);
    }

    [Fact]
    public void DeploymentStatus_ShowsRefreshButton()
    {
        var cut = Render<DeploymentStatus>();

        Assert.Contains("Refresh", cut.Markup);
    }

    [Fact]
    public void DeploymentStatus_ShowsEnvironmentColumn()
    {
        var cut = Render<DeploymentStatus>();

        Assert.Contains("prod", cut.Markup);
    }
}
