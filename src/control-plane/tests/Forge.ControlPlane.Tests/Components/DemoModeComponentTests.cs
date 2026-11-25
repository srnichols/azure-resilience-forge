using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Shared;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The data-reset and re-skin controls, the DEMO badge and the sample-data Deployments page follow
/// Forge:DemoMode — not the environment name — so a real deployment never shows them.
/// </summary>
public sealed class DemoModeComponentTests : PageTestBase
{
    private readonly Mock<IScenarioSwitcher> _switcher = new();

    public DemoModeComponentTests()
    {
        _switcher.SetupGet(s => s.CurrentScenarioId).Returns("default");
        Services.AddSingleton(_switcher.Object);
        Services.AddSingleton(Mock.Of<IBrandingService>(b => b.Current == new ResolvedBrand
        {
            ProductName = "Forge",
            ShortName = "Forge",
            Tagline = "Forge",
            PortalName = "Portal",
            Primary = "var(--accent-fill-rest)",
            Accent = "var(--accent-fill-rest)",
        }));
        Services.AddSingleton(Mock.Of<ICatalogService>());
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ScenarioAndBrandPickers_AppearOnlyInDemoMode(bool demoMode)
    {
        UseDemoMode(demoMode);
        UseEnvironment("Staging");

        var scenario = Render<ScenarioPicker>();
        var brand = Render<BrandPicker>();

        Assert.Equal(demoMode, scenario.Markup.Contains("Switch demo scenario", StringComparison.Ordinal));
        Assert.Equal(demoMode, brand.Markup.Contains("Switch partner brand", StringComparison.Ordinal));
    }

    [Fact]
    public void ScenarioPicker_KeepsTheServerScenario_WhenThePageLoads()
    {
        UseDemoMode(true);
        UseEnvironment("Staging");
        // The scenario is shared by everyone using the deployment, so a browser that remembers another one
        // (the picker used to store it) mustn't switch it for them.
        JSInterop.Setup<string?>("localStorage.getItem", "forge.scenario").SetResult("greenfield");
        Render<FluentToastProvider>(); // so a switch's toast can't be what fails the test

        Render<ScenarioPicker>();

        _switcher.Verify(s => s.ApplyAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void DeploymentStatus_ShowsItsSampleDeployments_OnlyInDemoMode(bool demoMode)
    {
        UseDemoMode(demoMode);

        var page = Render<DeploymentStatus>();

        Assert.Equal(demoMode, page.Markup.Contains("deploy-001", StringComparison.Ordinal));
        Assert.Equal(!demoMode, page.Markup.Contains("appears only in demo mode", StringComparison.Ordinal));
    }

    [Theory]
    [InlineData(true, ForgeRoles.Operator, true, false)]
    [InlineData(false, ForgeRoles.Operator, false, false)]
    [InlineData(false, ForgeRoles.PlatformAdmin, false, true)]
    [InlineData(true, ForgeRoles.PlatformAdmin, true, true)]
    public void NavMenu_ListsDeploymentsOnlyInDemoMode_AndSystemOnlyWithAnItem(bool demoMode, string role, bool deployments, bool config)
    {
        UseDemoMode(demoMode);
        var auth = this.AddAuthorization();
        auth.SetAuthorized($"{role}-user");
        auth.SetRoles(role);

        var nav = Render<NavMenu>();

        var links = nav.FindComponents<FluentNavItem>().Select(i => i.Instance.Href).ToList();
        Assert.Equal(deployments, links.Contains("/deployments"));
        Assert.Equal(config, links.Contains("/config"));
        Assert.Equal(config, links.Contains("/licenses"));
        Assert.Equal(deployments || config, nav.FindComponents<FluentNavCategory>().Any(c => c.Instance.Title == "System"));
    }

    [Fact]
    public void CommandPalette_OffersTheLicensesPage()
    {
        UseDemoMode(false);

        var palette = Render<CommandPalette>();

        Assert.Contains("Third-party licenses and upgrades", palette.Markup, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void CommandPalette_OffersDeploymentsOnlyInDemoMode(bool demoMode)
    {
        UseDemoMode(demoMode);

        var palette = Render<CommandPalette>();

        Assert.Equal(demoMode, palette.Markup.Contains("Bicep deployment status", StringComparison.Ordinal));
        Assert.Contains("Platform overview", palette.Markup, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void NavMenu_ListsTheSampleDataPagesOnlyInDemoMode(bool demoMode)
    {
        UseDemoMode(demoMode);
        var auth = this.AddAuthorization();
        auth.SetAuthorized("admin-user");
        auth.SetRoles(ForgeRoles.PlatformAdmin);

        var nav = Render<NavMenu>();

        var links = nav.FindComponents<FluentNavItem>().Select(i => i.Instance.Href).ToList();
        foreach (var href in new[] { "/agents", "/memory", "/memory/quarantine" })
            Assert.Equal(demoMode, links.Contains(href));
        Assert.Equal(demoMode, nav.FindComponents<FluentNavCategory>().Any(c => c.Instance.Title == "Intelligence"));
        Assert.Contains("/cells", links);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void CommandPalette_OffersTheSampleDataPagesOnlyInDemoMode(bool demoMode)
    {
        UseDemoMode(demoMode);

        var palette = Render<CommandPalette>();

        foreach (var description in new[] { "Foundry agent status", "OpenBrain semantic memory", "Review quarantined thoughts" })
            Assert.Equal(demoMode, palette.Markup.Contains(description, StringComparison.Ordinal));
        Assert.Contains("Platform overview", palette.Markup, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("Staging", true, "DEMO")]
    [InlineData("Development", true, "DEMO")]
    [InlineData("Staging", false, "STAGING")]
    public void EnvironmentBadge_ShowsDemo_WheneverDemoModeIsOn(string environment, bool demoMode, string expected)
    {
        UseDemoMode(demoMode);
        UseEnvironment(environment);

        var badge = Render<EnvironmentBadge>();

        Assert.Equal(expected, badge.Find("[role=status]").TextContent.Trim());
    }

    [Fact]
    public void EnvironmentBadge_IsHiddenInProduction()
    {
        UseDemoMode(false);
        UseEnvironment("Production");

        var badge = Render<EnvironmentBadge>();

        Assert.Empty(badge.FindAll("[role=status]"));
    }

    private void UseDemoMode(bool demoMode) =>
        Services.AddSingleton(Options.Create(new ForgeOptions { DemoMode = demoMode }));

    private void UseEnvironment(string name) =>
        Services.AddSingleton(Mock.Of<IWebHostEnvironment>(e => e.EnvironmentName == name));
}
