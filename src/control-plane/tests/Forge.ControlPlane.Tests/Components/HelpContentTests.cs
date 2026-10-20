using Forge.ControlPlane.Branding;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>The Help drawer's per-route blurbs: a page with help of its own shouldn't fall back to the generic one.</summary>
public sealed class HelpContentTests
{
    [Fact]
    public void Licenses_HasHelpOfItsOwn()
    {
        var entry = HelpContent.ForRoute("/licenses");

        Assert.Equal("Licenses", entry.Title);
        Assert.Contains("upgrade", entry.Blurb, StringComparison.OrdinalIgnoreCase);
    }
}
