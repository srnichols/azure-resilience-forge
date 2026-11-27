using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.Configuration;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class ScanResultsOptionsTests
{
    private const string Workspace = "00000000-0000-0000-0000-000000000000";

    [Fact]
    public void DefaultsAndBinding()
    {
        var defaults = new ScanResultsOptions();
        Assert.Equal("", defaults.Source);
        Assert.Equal("", defaults.WorkspaceId);
        Assert.Equal(30, defaults.LookbackDays);
        Assert.Equal(50, defaults.MaxRows);
        Assert.Equal(30, defaults.QueryTimeoutSeconds);
        Assert.Equal(30, defaults.CacheSeconds);
        Assert.Equal(4, defaults.MaxConcurrentQueries);

        var configuration = new ConfigurationBuilder().AddInMemoryCollection(new Dictionary<string, string?>
        {
            ["ScanResults:Source"] = " workspace ",
            ["ScanResults:WorkspaceId"] = Workspace,
            ["ScanResults:MaxRows"] = "12",
        }).Build();
        var options = new ScanResultsOptions();
        configuration.GetSection(ScanResultsOptions.SectionName).Bind(options);
        Assert.Equal("workspace", options.ResolveSource(false));
        Assert.Equal(12, options.MaxRows);
    }

    [Theory]
    [InlineData(true, "", "", "demo")]
    [InlineData(true, " DeMo ", "bad", "demo")]
    [InlineData(true, " ", "bad", "demo")]
    [InlineData(false, "", "", "unconfigured")]
    [InlineData(false, " ", Workspace, "workspace")]
    [InlineData(false, " WORKSPACE ", Workspace, "workspace")]
    public void ResolvesSources(bool demoMode, string source, string workspace, string expected)
    {
        Assert.Equal(expected, new ScanResultsOptions { Source = source, WorkspaceId = workspace }.ResolveSource(demoMode));
    }

    [Theory]
    [InlineData(true, "other", "", "ScanResults:Source must be empty, 'demo' or 'workspace'.")]
    [InlineData(false, "other", "", "ScanResults:Source must be empty, 'demo' or 'workspace'.")]
    [InlineData(true, "workspace", "", "ScanResults:Source 'workspace' can't be used while Forge:DemoMode is on. Turn demo mode off, or leave ScanResults:Source empty.")]
    [InlineData(false, "demo", "", "ScanResults:Source 'demo' needs Forge:DemoMode. Turn demo mode on, or use 'workspace'.")]
    [InlineData(false, "workspace", "", "ScanResults:WorkspaceId must be the workspace ID (a GUID) when ScanResults:Source is 'workspace'.")]
    [InlineData(false, "", "invalid", "ScanResults:WorkspaceId must be the workspace ID (a GUID) when ScanResults:Source is 'workspace'.")]
    public void InvalidConfigurationFails(bool demoMode, string source, string workspace, string message)
    {
        var options = new ScanResultsOptions { Source = source, WorkspaceId = workspace };
        Assert.Equal(message, Assert.Throws<InvalidOperationException>(() => options.ResolveSource(demoMode)).Message);
    }

    [Theory]
    [InlineData("LookbackDays", 1, 90)]
    [InlineData("MaxRows", 1, 100)]
    [InlineData("QueryTimeoutSeconds", 5, 120)]
    [InlineData("CacheSeconds", 0, 300)]
    [InlineData("MaxConcurrentQueries", 1, 8)]
    public void RangesAreEnforcedInBothModes(string name, int min, int max)
    {
        foreach (var demoMode in new[] { false, true })
        {
            foreach (var value in new[] { min, max, min - 1, max + 1 })
            {
                var options = new ScanResultsOptions();
                typeof(ScanResultsOptions).GetProperty(name)!.SetValue(options, value);
                if (value >= min && value <= max)
                {
                    options.ResolveSource(demoMode);
                }
                else
                {
                    Assert.Equal($"ScanResults:{name} must be between {min} and {max}.",
                        Assert.Throws<InvalidOperationException>(() => options.ResolveSource(demoMode)).Message);
                }
            }
        }
    }
}
