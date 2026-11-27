using Bunit;
using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

public sealed class ScanResultsSourceBadgeTests : PageTestBase
{
    public static TheoryData<string, string, string, string> Sources => new()
    {
        { ScanResultsSources.Demo, "Demo data", StatusColors.Info, "DR results come from demo data." },
        { ScanResultsSources.Workspace, "Workspace results", StatusColors.Success, "DR results come from the configured Log Analytics workspace." },
        { ScanResultsSources.Unconfigured, "Not configured", StatusColors.Warning, "Recorded drill results are not configured." },
    };

    [Theory]
    [MemberData(nameof(Sources))]
    public void Badge_NamesTheReaderSource_UsesStatusColors_AndHasAnAccessibleDescription(
        string source, string label, string color, string description)
    {
        UseReader(source);
        Render<FluentTooltipProvider>();

        var cut = Render<DrReports>();

        var badge = cut.Find("fluent-badge");
        Assert.Equal(label, badge.TextContent.Trim());
        Assert.Contains(color, badge.OuterHtml, StringComparison.Ordinal);
        Assert.Equal(description, badge.GetAttribute("aria-description"));
    }

    private void UseReader(string source)
    {
        var reader = new Mock<IScanResultsReader>();
        reader.SetupGet(value => value.Source).Returns(source);
        Services.AddSingleton<IScanResultsReader>(reader.Object);
    }
}