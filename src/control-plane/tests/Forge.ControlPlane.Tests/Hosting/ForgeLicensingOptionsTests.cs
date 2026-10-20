using Forge.ControlPlane.Licensing;
using Microsoft.Extensions.Configuration;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// Which ApexCharts license the deployment records (<c>Forge:Licensing:ChartsEdition</c>): the free Community
/// license unless an administrator says otherwise, read case-insensitively, and refused at startup when it names
/// no edition, so a typo can't leave the Licenses page showing something nobody meant.
/// </summary>
public sealed class ForgeLicensingOptionsTests
{
    [Fact]
    public void ChartsEdition_IsCommunity_UntilAPaidLicenseIsRecorded()
    {
        Assert.Equal(ChartsLicenseEdition.Community, new ForgeOptions().Licensing.ChartsEdition);
    }

    [Fact]
    public void ChartsEdition_WithoutASetting_IsCommunity()
    {
        var options = Bind([]);

        Assert.Equal(ChartsLicenseEdition.Community, options.Licensing.ChartsEdition);
    }

    [Theory]
    [InlineData("Community", ChartsLicenseEdition.Community)]
    [InlineData("commercial", ChartsLicenseEdition.Commercial)]
    [InlineData("OEM", ChartsLicenseEdition.Oem)]
    public void ChartsEdition_ReadsTheSettingByName(string setting, ChartsLicenseEdition expected)
    {
        var options = Bind(new() { [ChartsLicense.Setting] = setting });

        Assert.Equal(expected, options.Licensing.ChartsEdition);
    }

    [Fact]
    public void ChartsEdition_AnUnknownName_FailsToBind_NamingTheSetting()
    {
        var ex = Assert.Throws<InvalidOperationException>(() => Bind(new() { [ChartsLicense.Setting] = "Platinum" }));

        Assert.Contains(ChartsLicense.Setting, ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void EnsureValid_AcceptsEveryEdition()
    {
        foreach (var edition in Enum.GetValues<ChartsLicenseEdition>())
        {
            new ForgeLicensingOptions { ChartsEdition = edition }.EnsureValid();
        }
    }

    [Fact]
    public void EnsureValid_RefusesANumberNoEditionStandsFor_ListingTheNames()
    {
        var options = new ForgeLicensingOptions { ChartsEdition = (ChartsLicenseEdition)7 };

        var ex = Assert.Throws<InvalidOperationException>(options.EnsureValid);

        Assert.Contains(ChartsLicense.Setting, ex.Message, StringComparison.Ordinal);
        Assert.All(Enum.GetNames<ChartsLicenseEdition>(), name => Assert.Contains(name, ex.Message, StringComparison.Ordinal));
    }

    private static ForgeOptions Bind(Dictionary<string, string?> settings) =>
        new ConfigurationBuilder()
            .AddInMemoryCollection(settings)
            .Build()
            .GetSection(ForgeOptions.SectionName)
            .Get<ForgeOptions>() ?? new ForgeOptions();
}
