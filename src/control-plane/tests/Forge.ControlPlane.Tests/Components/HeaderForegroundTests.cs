using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The header text a partner-branded portal gets when its brand sets a header fill but no header text colour. The
/// fallback is a design token (<c>--on-header-fill</c>), not a hex literal in the layout: the UX lint bans hex colours
/// in Razor files, and a token the stylesheet stopped defining would leave the header controls without a colour.
/// </summary>
public sealed class HeaderForegroundTests : MainLayoutTestBase
{
    [Fact]
    public void ABrandWithAHeaderFillButNoHeaderTextColour_GetsTheHeaderTextToken()
    {
        UseBrand(headerBackground: "#0b1f33");
        SignInWith(ForgeRoles.Operator);

        var routes = RenderRoutesAt("/not-found");

        Assert.Contains("--forge-header-fg: var(--on-header-fill);", routes.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void ABrandThatSetsItsOwnHeaderTextColour_KeepsIt()
    {
        UseBrand(headerBackground: "#0b1f33", headerForeground: "#fef3c7");
        SignInWith(ForgeRoles.Operator);

        var routes = RenderRoutesAt("/not-found");

        Assert.Contains("--forge-header-fg: #fef3c7;", routes.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("--on-header-fill", routes.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void TheStylesheet_DefinesTheHeaderTextToken()
    {
        var stylesheet = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Source", "forge-portal.css"));

        Assert.Matches(@"--on-header-fill:\s*#[0-9a-fA-F]{6};", stylesheet);
    }
}
