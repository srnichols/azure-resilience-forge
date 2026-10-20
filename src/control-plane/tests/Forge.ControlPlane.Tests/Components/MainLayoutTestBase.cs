using Bunit;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Moq;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// A test context that can render the whole app shell: <c>Routes</c> with <c>MainLayout</c> around the page. The layout's
/// header needs the services registered here (environment badge, scenario and brand pickers, account menu).
/// </summary>
public abstract class MainLayoutTestBase : PageTestBase
{
    protected MainLayoutTestBase()
    {
        UseBrand();
        Services.AddSingleton(Mock.Of<IScenarioSwitcher>(s => s.CurrentScenarioId == "default"));
        Services.AddSingleton(Mock.Of<ICatalogService>());
        Services.AddSingleton(Options.Create(new ForgeOptions()));
        Services.AddSingleton<IConfiguration>(new ConfigurationBuilder().Build());
        Services.AddSingleton(Mock.Of<IWebHostEnvironment>(e => e.EnvironmentName == "Staging"));
    }

    /// <summary>Renders the shell with a brand that has these header colours (none, by default). Call it before the first render.</summary>
    protected void UseBrand(string? headerBackground = null, string? headerForeground = null) =>
        Services.AddSingleton(Mock.Of<IBrandingService>(b => b.Current == new ResolvedBrand
        {
            ProductName = "Forge",
            ShortName = "Forge",
            Tagline = "Forge",
            PortalName = "Portal",
            Primary = "var(--accent-fill-rest)",
            Accent = "var(--accent-fill-rest)",
            HeaderBackground = headerBackground,
            HeaderForeground = headerForeground,
        }));

    protected void SignInWith(params string[] roles)
    {
        var authorization = AddAuthorization();
        authorization.SetAuthorized("test-user");
        authorization.SetRoles(roles);
    }

    // Register every service first: setting the renderer info builds the service provider.
    protected IRenderedComponent<Routes> RenderRoutesAt(string uri)
    {
        SetRendererInfo(new RendererInfo("Server", isInteractive: true));
        Services.GetRequiredService<NavigationManager>().NavigateTo(uri);
        return Render<Routes>();
    }
}
