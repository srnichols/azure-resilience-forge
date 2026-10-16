using Bunit;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// While a blade is open the script makes the page behind it inert, which blocks and hides everything inside that
/// element. The blade layer therefore has to sit outside it, or the blade would be made inert too.
/// </summary>
public sealed class BladeLayerPlacementTests : MainLayoutTestBase
{
    [Fact]
    public async Task TheBladeLayer_SitsOutsideThePageItMakesInert()
    {
        SignInWith(ForgeRoles.Operator);
        await Services.GetRequiredService<IBladeService>().PushAsync<TestBlade>();

        var routes = RenderRoutesAt("/not-found");

        var page = routes.Find(".forge-app-layout");
        Assert.Null(page.QuerySelector(".forge-blade-overlay"));
        Assert.NotNull(routes.Find(".forge-blade-overlay"));
    }
}
