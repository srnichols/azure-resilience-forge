using System.Text.RegularExpressions;
using Bunit;
using Forge.ControlPlane.Licensing;
using Forge.ControlPlane.Pages;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// The Licenses page (<c>/licenses</c>): which license the charts library is used under, who needs to upgrade, a
/// one-click route to doing so, and how to record the license once it is bought. The summary and the links come from
/// <see cref="ChartsLicense"/>; what the page adds is the layout and the choice of what to offer for each edition.
/// </summary>
public sealed class LicensesPageTests : PageTestBase
{
    [Fact]
    public void Licenses_NamesTheChartsLibrary_ItsVersion_AndThePackageItShipsIn()
    {
        var cut = RenderWith(ChartsLicenseEdition.Community);

        Assert.Contains(ChartsLicense.Library, cut.Markup, StringComparison.Ordinal);
        Assert.Contains(ChartsLicense.BundledVersion, cut.Markup, StringComparison.Ordinal);
        Assert.Contains(ChartsLicense.WrapperPackage, cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void Licenses_GuidesTheThreeCases_InPlainEnglish()
    {
        var cut = RenderWith(ChartsLicenseEdition.Community);

        Assert.Contains("Which license do I need?", cut.Markup, StringComparison.Ordinal);
        Assert.Contains(ChartsLicense.FreeThreshold, cut.Markup, StringComparison.Ordinal);
        Assert.Contains("OEM", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void Licenses_FreeCase_AppliesTheLimitToTheWholeGroup_NonProfitsAndSchoolsIncluded()
    {
        var cut = RenderWith(ChartsLicenseEdition.Community);

        var text = Regex.Replace(cut.Markup, @"\s+", " ");
        Assert.Contains(ChartsLicense.FreeEligibility, text, StringComparison.Ordinal);
        // ApexCharts counts a non-profit's operating budget against the same limit, so no size of non-profit is free outright.
        Assert.DoesNotContain("non-profit or educator", text, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void Licenses_PointsAtTheNoticesFile_ForEveryOtherComponent()
    {
        var cut = RenderWith(ChartsLicenseEdition.Community);

        Assert.Contains("THIRD-PARTY-NOTICES.md", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void Licenses_FreeCase_SaysWhatKeepingTheFreeLicenseTakes()
    {
        var cut = RenderWith(ChartsLicenseEdition.Community);

        var text = Regex.Replace(cut.Markup, @"\s+", " ");
        Assert.Contains("notices intact", text, StringComparison.Ordinal);
        Assert.Contains("if you grow past the limit", text, StringComparison.Ordinal);
    }

    [Fact]
    public void Licenses_FreeEdition_ShowsTheFreeStanding_AndOffersTheUpgrade()
    {
        var cut = RenderWith(ChartsLicenseEdition.Community);

        Assert.Contains(ChartsLicense.Describe(ChartsLicenseEdition.Community).Label, cut.Markup, StringComparison.Ordinal);
        var upgrade = Link(cut, "Upgrade your license");
        Assert.Equal(ChartsLicense.PricingUrl.AbsoluteUri, upgrade.GetAttribute("href"));
    }

    [Theory]
    [InlineData(ChartsLicenseEdition.Commercial)]
    [InlineData(ChartsLicenseEdition.Oem)]
    public void Licenses_PaidEdition_ShowsThePaidStanding_AndNoUpgrade(ChartsLicenseEdition edition)
    {
        var cut = RenderWith(edition);

        Assert.Contains(ChartsLicense.Describe(edition).Label, cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("Upgrade your license", cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain(ChartsLicense.Describe(ChartsLicenseEdition.Community).Label, cut.Markup, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(ChartsLicenseEdition.Community, "Upgrade your license")]
    [InlineData(ChartsLicenseEdition.Commercial, "Read the license terms")]
    [InlineData(ChartsLicenseEdition.Oem, "Read the license terms")]
    public void Licenses_ExternalLinks_OpenInANewTab_WithoutLeakingThePortalPage(ChartsLicenseEdition edition, string text)
    {
        var cut = RenderWith(edition);

        var link = Link(cut, text);

        Assert.Equal("_blank", link.GetAttribute("target"));
        Assert.Contains("noopener", link.GetAttribute("rel"), StringComparison.Ordinal);
        Assert.Contains("noreferrer", link.GetAttribute("rel"), StringComparison.Ordinal);
    }

    [Theory]
    [MemberData(nameof(Editions))]
    public void Licenses_AlwaysLinksToTheLicenseTerms(ChartsLicenseEdition edition)
    {
        var cut = RenderWith(edition);

        Assert.Equal(ChartsLicense.TermsUrl.AbsoluteUri, Link(cut, "Read the license terms").GetAttribute("href"));
    }

    [Fact]
    public void Licenses_ExplainsHowToRecordALicense_ByTheSettingAndTheBicepParameter()
    {
        var cut = RenderWith(ChartsLicenseEdition.Community);

        Assert.Contains(ChartsLicense.SettingEnvironmentVariable, cut.Markup, StringComparison.Ordinal);
        Assert.Contains(ChartsLicense.BicepParameter, cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void Licenses_SaysWhenTheTermsWereChecked_AndThatItIsNotLegalAdvice()
    {
        var cut = RenderWith(ChartsLicenseEdition.Community);

        Assert.Contains(ChartsLicense.TermsCheckedOnText, cut.Markup, StringComparison.Ordinal);
        Assert.Contains("not legal advice", cut.Markup, StringComparison.Ordinal);
    }

    public static TheoryData<ChartsLicenseEdition> Editions => [.. Enum.GetValues<ChartsLicenseEdition>()];

    private IRenderedComponent<Licenses> RenderWith(ChartsLicenseEdition edition)
    {
        Services.AddSingleton(Options.Create(new ForgeOptions { Licensing = { ChartsEdition = edition } }));
        return Render<Licenses>();
    }

    private static AngleSharp.Dom.IElement Link(IRenderedComponent<Licenses> cut, string text) =>
        cut.FindAll("fluent-anchor-button").Single(anchor => anchor.TextContent.Contains(text, StringComparison.Ordinal));
}
