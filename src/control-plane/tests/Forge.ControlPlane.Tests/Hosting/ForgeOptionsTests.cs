using Microsoft.Extensions.FileProviders;
using Microsoft.Extensions.Hosting;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// Verifies the demo-mode guard: demo mode signs every visitor in as an administrator,
/// so it is refused in the Production environment and allowed everywhere else.
/// </summary>
public sealed class ForgeOptionsTests
{
    [Fact]
    public void EnsureAllowedIn_RefusesDemoModeInProduction()
    {
        var options = new ForgeOptions { DemoMode = true };

        var ex = Assert.Throws<InvalidOperationException>(() => options.EnsureAllowedIn(Environment("Production")));

        Assert.Contains("architecture policy", ex.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("Development")]
    [InlineData("Staging")]
    public void EnsureAllowedIn_AllowsDemoModeOutsideProduction(string environmentName)
    {
        new ForgeOptions { DemoMode = true }.EnsureAllowedIn(Environment(environmentName));
    }

    [Fact]
    public void EnsureAllowedIn_AllowsProductionWithoutDemoMode()
    {
        new ForgeOptions { DemoMode = false }.EnsureAllowedIn(Environment("Production"));
    }

    private static StubHostEnvironment Environment(string name) => new() { EnvironmentName = name };

    private sealed class StubHostEnvironment : IHostEnvironment
    {
        public string EnvironmentName { get; set; } = string.Empty;

        public string ApplicationName { get; set; } = "Forge.ControlPlane";

        public string ContentRootPath { get; set; } = string.Empty;

        public IFileProvider ContentRootFileProvider { get; set; } = new NullFileProvider();
    }
}
