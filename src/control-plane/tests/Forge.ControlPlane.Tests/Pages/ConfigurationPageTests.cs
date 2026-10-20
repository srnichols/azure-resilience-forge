using Bunit;
using Forge.ControlPlane.Pages;
using Microsoft.FluentUI.AspNetCore.Components;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>Verifies Configuration.razor renders its sections and that Save completes on the injected clock.</summary>
public class ConfigurationPageTests : PageTestBase
{
    [Fact]
    public void Configuration_RendersWithoutError()
    {
        var cut = Render<Configuration>();

        cut.MarkupMatches(cut.Markup); // No exception = pass
        Assert.Contains("Platform Configuration", cut.Markup);
    }

    [Fact]
    public void Configuration_ShowsTtlSection()
    {
        var cut = Render<Configuration>();

        Assert.Contains("CELL Time-to-Live Defaults", cut.Markup);
    }

    [Fact]
    public void Configuration_ShowsBudgetSection()
    {
        var cut = Render<Configuration>();

        Assert.Contains("Budget Alert Thresholds", cut.Markup);
    }

    [Fact]
    public void Configuration_ShowsPluginSection()
    {
        var cut = Render<Configuration>();

        Assert.Contains("Plugin Pipeline Settings", cut.Markup);
    }

    [Fact]
    public void Configuration_ShowsAlertSection()
    {
        var cut = Render<Configuration>();

        Assert.Contains("Alert Configuration", cut.Markup);
    }

    [Fact]
    public void Configuration_HasSaveButton()
    {
        var cut = Render<Configuration>();

        Assert.Contains("Save Configuration", cut.Markup);
    }

    [Fact]
    public void Configuration_HasResetButton()
    {
        var cut = Render<Configuration>();

        Assert.Contains("Reset to Defaults", cut.Markup);
    }

    [Fact]
    public async Task Configuration_Save_FinishesWhenTheClockReachesThreeHundredMilliseconds()
    {
        Render<FluentToastProvider>(); // the success toast needs the provider MainLayout hosts
        var cut = Render<Configuration>();

        cut.FindAll("fluent-button").Single(b => b.TextContent.Contains("Save Configuration")).Click();
        Assert.Contains("Saving…", cut.Markup);

        // The simulated save waits on the injected clock, so real time alone never finishes it.
        await Task.Delay(TimeSpan.FromMilliseconds(500), Xunit.TestContext.Current.CancellationToken);
        Assert.DoesNotContain("Configuration saved successfully.", cut.Markup);

        Clock.Advance(TimeSpan.FromMilliseconds(300));
        cut.WaitForAssertion(() => Assert.Contains("Configuration saved successfully.", cut.Markup), DispatcherWait);
        Assert.Contains("Save Configuration", cut.Markup);
    }
}
