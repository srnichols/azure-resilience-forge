using Bunit;
using Forge.ControlPlane.Pages;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>Verifies Operations.razor renders without errors.</summary>
public class OperationsPageTests : PageTestBase
{
    [Fact]
    public void Operations_RendersWithoutError()
    {
        var cut = Render<Operations>();

        cut.MarkupMatches(cut.Markup);
        Assert.Contains("Operations", cut.Markup);
    }

    [Fact]
    public void Operations_ShowsFilterControls()
    {
        var cut = Render<Operations>();

        Assert.Contains("Filter", cut.Markup);
    }
}
