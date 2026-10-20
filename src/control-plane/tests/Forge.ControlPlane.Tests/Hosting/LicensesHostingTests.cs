using System.Net;
using Forge.ControlPlane.Licensing;
using Microsoft.AspNetCore.Hosting;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// The real app, started the way a deployment starts it, shows the license that <c>Forge:Licensing:ChartsEdition</c>
/// records on <c>/licenses</c>, and refuses a setting that names no edition instead of showing something nobody meant.
/// </summary>
public sealed class LicensesHostingTests
{
    [Fact]
    public async Task DeployedDemo_ShowsTheFreeLicense_WhenTheCommunityLicenseIsRecorded()
    {
        // Pinned, so a developer's own Forge__Licensing__ChartsEdition (the documentation tells them to set it for local
        // runs) can't change the answer. What an unset setting means is covered where it is bound: ForgeLicensingOptionsTests.
        await using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.UseSetting(ChartsLicense.Setting, nameof(ChartsLicenseEdition.Community)));
        using var client = factory.CreateClient();

        using var response = await client.GetAsync("/licenses", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        var html = await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken);
        Assert.Contains(ChartsLicense.Describe(ChartsLicenseEdition.Community).Label, html, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("Commercial", ChartsLicenseEdition.Commercial)]
    [InlineData("oem", ChartsLicenseEdition.Oem)]
    public async Task DeployedDemo_ShowsTheLicenseTheSettingRecords(string setting, ChartsLicenseEdition expected)
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.UseSetting(ChartsLicense.Setting, setting));
        using var client = factory.CreateClient();

        var html = await client.GetStringAsync("/licenses", TestContext.Current.CancellationToken);

        Assert.Contains(ChartsLicense.Describe(expected).Label, html, StringComparison.Ordinal);
        Assert.DoesNotContain("Upgrade your license", html, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("Platinum")]
    [InlineData("7")]
    public void Startup_RefusesAnEditionNoNameStandsFor(string setting)
    {
        using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.UseSetting(ChartsLicense.Setting, setting));

        var ex = Assert.ThrowsAny<Exception>(() => factory.CreateClient());

        Assert.Contains(ChartsLicense.Setting, ex.ToString(), StringComparison.Ordinal);
    }
}
