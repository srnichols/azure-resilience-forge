using Bunit;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Tests.Pages;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// A blade is a dialog to assistive technology: the browser announces it by its title when focus lands in it, and the
/// container can take focus, which the blade layer relies on to put the keyboard inside the blade that opened.
/// </summary>
public sealed class BladeSemanticsTests : PageTestBase
{
    [Fact]
    public void ABlade_IsADialogNamedByItsTitle_ThatCanTakeFocus()
    {
        var cut = Render<Blade>(parameters => parameters.Add(blade => blade.Title, "Register Partner"));

        var dialog = cut.Find(".forge-blade");

        Assert.Equal("dialog", dialog.GetAttribute("role"));
        Assert.Equal("true", dialog.GetAttribute("aria-modal"));
        Assert.Equal("-1", dialog.GetAttribute("tabindex"));
        var title = cut.Find($"#{dialog.GetAttribute("aria-labelledby")}");
        Assert.Equal("Register Partner", title.TextContent.Trim());
    }

    [Fact]
    public void StackedBlades_AreEachNamedByTheirOwnTitle()
    {
        var first = Render<Blade>(parameters => parameters.Add(blade => blade.Title, "First"));
        var second = Render<Blade>(parameters => parameters.Add(blade => blade.Title, "Second"));

        Assert.NotEqual(first.Find(".forge-blade").GetAttribute("aria-labelledby"), second.Find(".forge-blade").GetAttribute("aria-labelledby"));
    }
}
