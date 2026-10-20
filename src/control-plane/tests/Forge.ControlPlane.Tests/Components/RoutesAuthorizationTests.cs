using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The router enforces page authorization for in-app navigation (AuthorizeRouteView). A direct
/// request is checked by the authorization middleware, but a click inside a running circuit never
/// reaches it, so the router itself must refuse a page the user's roles don't allow.
/// </summary>
public sealed class RoutesAuthorizationTests : MainLayoutTestBase
{
    [Theory]
    [InlineData("/config")]
    [InlineData("/licenses")]
    public void AdminPage_ShowsAccessDenied_ToAnOperator(string page)
    {
        SignInWith(ForgeRoles.Operator);

        var routes = RenderRoutesAt(page);

        Assert.Contains("Access denied", routes.Markup);
    }

    [Fact]
    public void Page_RendersForAUserItAllows()
    {
        SignInWith(ForgeRoles.Operator);

        var routes = RenderRoutesAt("/not-found");

        Assert.Contains("Page not found", routes.Markup);
        Assert.DoesNotContain("Access denied", routes.Markup);
    }
}
