using System.Text.RegularExpressions;
using Forge.ControlPlane.Licensing;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// <c>control-plane.bicep</c> is how the recorded ApexCharts license reaches a deployed app, so its parameter must
/// accept exactly the editions the app reads, default to the free one, and set the setting the app binds. A mismatch
/// would only show up when someone deploys with a value the app then refuses at startup.
/// The test project copies the template into its output folder (Forge.ControlPlane.Tests.csproj).
/// </summary>
public sealed partial class ChartsLicenseBicepTests
{
    // The parameter's @allowed list and its default, written on consecutive lines.
    [GeneratedRegex(@"@allowed\(\[(?<allowed>[^\]]*)\]\)\s*param\s+chartsLicenseEdition\s+string\s*=\s*'(?<default>[^']+)'")]
    private static partial Regex EditionParameter();

    [GeneratedRegex("'(?<value>[^']+)'")]
    private static partial Regex QuotedValue();

    [Fact]
    public void Parameter_AllowsEveryEdition_AndDefaultsToTheFreeOne()
    {
        var parameter = EditionParameter().Match(Template());

        Assert.True(parameter.Success, "control-plane.bicep needs an @allowed(...) param chartsLicenseEdition string = '...' declaration.");
        var allowed = QuotedValue().Matches(parameter.Groups["allowed"].Value).Select(match => match.Groups["value"].Value);
        Assert.Equal(Enum.GetNames<ChartsLicenseEdition>().Order(StringComparer.Ordinal), allowed.Order(StringComparer.Ordinal));
        Assert.Equal(nameof(ChartsLicenseEdition.Community), parameter.Groups["default"].Value);
    }

    [Fact]
    public void Template_PassesTheParameterToTheAppAsTheSettingItBinds()
    {
        var setting = $@"name:\s*'{Regex.Escape(ChartsLicense.SettingEnvironmentVariable)}'\s*,\s*value:\s*chartsLicenseEdition\b";

        Assert.Matches(setting, Template());
    }

    private static string Template() =>
        File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Bicep", "control-plane.bicep"));
}
