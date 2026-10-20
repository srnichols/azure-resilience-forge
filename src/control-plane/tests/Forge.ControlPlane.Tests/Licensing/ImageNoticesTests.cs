using Forge.ControlPlane.Licensing;
using Xunit;

namespace Forge.ControlPlane.Tests.Licensing;

/// <summary>
/// The container image carries src/control-plane/THIRD-PARTY-NOTICES.md, and that file reproduces the license that
/// ships with the ApexCharts.js bundle. ChartsLicenseTests already fails when the bundled version moves, until the
/// license summary is re-read; this fails until the notices name the new version too.
/// </summary>
public sealed class ImageNoticesTests
{
    // The test project's copy of the file (see its csproj).
    private static readonly string Notices = Path.Combine(AppContext.BaseDirectory, "Licensing", "THIRD-PARTY-NOTICES.md");

    [Fact]
    public void TheImageNotices_NameTheBundledApexChartsVersion()
    {
        var text = File.ReadAllText(Notices);

        Assert.True(
            text.Contains($"{ChartsLicense.Library} {ChartsLicense.BundledVersion}", StringComparison.Ordinal),
            $"src/control-plane/THIRD-PARTY-NOTICES.md doesn't mention {ChartsLicense.Library} {ChartsLicense.BundledVersion}. "
            + "In its ApexCharts section, replace the license text with the LICENSE file that ships with that version "
            + "(npm pack apexcharts@VERSION) and update the version the section names.");
    }

    [Fact]
    public void TheImageNotices_ReproduceTheLicenseTextsTheImageNeeds()
    {
        var text = File.ReadAllText(Notices);

        // One marker line per text: ApexCharts' license file, the standard MIT and Apache-2.0 texts, and ChilliCream's.
        foreach (var marker in new[] { "License Options for ApexCharts", "Permission is hereby granted, free of charge", "Apache License", "ChilliCream License 1.0" })
        {
            Assert.True(
                text.Contains(marker, StringComparison.Ordinal),
                $"src/control-plane/THIRD-PARTY-NOTICES.md doesn't contain \"{marker}\". Run scripts/Update-ThirdPartyNotices.ps1 and commit the result.");
        }
    }
}
