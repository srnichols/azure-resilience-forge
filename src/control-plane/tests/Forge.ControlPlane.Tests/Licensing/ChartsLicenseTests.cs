using System.Text.RegularExpressions;
using System.Xml.Linq;
using Forge.ControlPlane.Licensing;
using Xunit;

namespace Forge.ControlPlane.Tests.Licensing;

/// <summary>
/// The Licenses page tells an administrator which license the portal's charts library is used under, so what it says
/// has to stay true:
///   1. Every edition has a plain-English standing, and only the free one offers the upgrade.
///   2. The links lead to the ApexCharts site, over https.
///   3. The summary was written for the ApexCharts.js that the portal ships. ApexCharts.js 4.x was MIT; 5.x and later
///      are dual-licensed. So when Blazor-ApexCharts is bumped, or its bundle changes, these tests fail until someone
///      has re-read the terms and updated <see cref="ChartsLicense"/>.
///   4. The place that restates the version, the comment above the package pin, says what <see cref="ChartsLicense"/>
///      says, so updating one without the other fails here too. (The public repository's copy of this class also
///      checks its documentation page, which lives in that repository's site.)
/// </summary>
public sealed partial class ChartsLicenseTests
{
    // Copies the test project makes of the central package pins and of the ApexCharts.js bundle (see its csproj).
    private static readonly string Copies = Path.Combine(AppContext.BaseDirectory, "Licensing");

    // The bundle opens with a banner comment: /*! ApexCharts v5.3.6 ...
    [GeneratedRegex(@"ApexCharts v(?<version>\d+\.\d+\.\d+)")]
    private static partial Regex BundleBanner();

    public static TheoryData<ChartsLicenseEdition> Editions => [.. Enum.GetValues<ChartsLicenseEdition>()];

    [Theory]
    [MemberData(nameof(Editions))]
    public void Describe_GivesEveryEditionALabelAndASummary(ChartsLicenseEdition edition)
    {
        var standing = ChartsLicense.Describe(edition);

        Assert.Equal(edition, standing.Edition);
        Assert.False(string.IsNullOrWhiteSpace(standing.Label));
        Assert.False(string.IsNullOrWhiteSpace(standing.Summary));
    }

    [Fact]
    public void Describe_LabelsTheEditionsApart()
    {
        var editions = Enum.GetValues<ChartsLicenseEdition>();

        var labels = editions.Select(edition => ChartsLicense.Describe(edition).Label).Distinct(StringComparer.Ordinal);

        Assert.Equal(editions.Length, labels.Count());
    }

    [Theory]
    [InlineData(ChartsLicenseEdition.Community, false, true)]
    [InlineData(ChartsLicenseEdition.Commercial, true, false)]
    [InlineData(ChartsLicenseEdition.Oem, true, false)]
    public void Describe_OffersTheUpgradeOnlyWhileTheFreeLicenseIsRecorded(ChartsLicenseEdition edition, bool isPaid, bool offersUpgrade)
    {
        var standing = ChartsLicense.Describe(edition);

        Assert.Equal(isPaid, standing.IsPaid);
        Assert.Equal(offersUpgrade, standing.OffersUpgrade);
    }

    [Fact]
    public void Describe_TheFreeStanding_NamesTheFreeLimit()
    {
        var summary = ChartsLicense.Describe(ChartsLicenseEdition.Community).Summary;

        Assert.Contains(ChartsLicense.FreeThreshold, summary, StringComparison.Ordinal);
    }

    [Fact]
    public void FreeEligibility_CountsTheWholeGroup_AndDoesNotExemptNonProfitsOrSchools()
    {
        // ApexCharts applies one limit to the organization, its parent company, affiliates and entities under common
        // control, and to non-profits and schools (which count their operating budget).
        var eligibility = ChartsLicense.FreeEligibility;

        Assert.Contains(ChartsLicense.FreeThreshold, eligibility, StringComparison.Ordinal);
        Assert.Contains("parent company", eligibility, StringComparison.Ordinal);
        Assert.Contains("affiliates", eligibility, StringComparison.Ordinal);
        Assert.Contains("common control", eligibility, StringComparison.Ordinal);
        Assert.Contains("non-profits and schools included", eligibility, StringComparison.Ordinal);
    }

    [Fact]
    public void FreeThreshold_NamesItsCurrency()
    {
        Assert.EndsWith("USD", ChartsLicense.FreeThreshold, StringComparison.Ordinal);
    }

    [Fact]
    public void Describe_AnEditionTheEnumDoesNotDefine_IsRefused()
    {
        Assert.Throws<ArgumentOutOfRangeException>(() => ChartsLicense.Describe((ChartsLicenseEdition)99));
    }

    [Fact]
    public void Links_PointAtTheApexChartsSiteOverHttps()
    {
        foreach (var link in new[] { ChartsLicense.TermsUrl, ChartsLicense.PricingUrl })
        {
            Assert.Equal(Uri.UriSchemeHttps, link.Scheme);
            Assert.Equal("apexcharts.com", link.Host);
        }
    }

    [Fact]
    public void ReviewedWrapperVersion_IsTheVersionTheCentralPackagePinsSay()
    {
        var props = XDocument.Load(Path.Combine(Copies, "Directory.Packages.props"));
        var pinned = props.Descendants("PackageVersion")
            .Single(package => (string?)package.Attribute("Include") == ChartsLicense.WrapperPackage)
            .Attribute("Version")?.Value;

        Assert.True(
            pinned == ChartsLicense.ReviewedWrapperVersion,
            $"{ChartsLicense.WrapperPackage} is pinned at {pinned}, but the license summary was written for {ChartsLicense.ReviewedWrapperVersion}. "
            + "Re-read the ApexCharts license terms, then update ChartsLicense (the versions and TermsCheckedOn), the Licenses documentation in the public repository "
            + "and the comment above the pin in Directory.Packages.props.");
    }

    [Fact]
    public void BundledVersion_IsTheApexChartsJsThePackageShips()
    {
        var banner = File.ReadLines(Path.Combine(Copies, "apexcharts.esm.js"))
            .Take(4)
            .Select(line => BundleBanner().Match(line))
            .FirstOrDefault(match => match.Success);

        Assert.NotNull(banner);
        Assert.True(
            banner.Groups["version"].Value == ChartsLicense.BundledVersion,
            $"{ChartsLicense.WrapperPackage} ships ApexCharts.js {banner.Groups["version"].Value}, but the license summary says {ChartsLicense.BundledVersion}. "
            + "Check which license that version is under, then update ChartsLicense.");
    }

    [Fact]
    public void ThePinComment_NamesTheBundledVersion()
    {
        var props = Regex.Replace(File.ReadAllText(Path.Combine(Copies, "Directory.Packages.props")), @"\s+", " ");

        Assert.Contains($"{ChartsLicense.Library} {ChartsLicense.BundledVersion}", props, StringComparison.Ordinal);
    }
}
