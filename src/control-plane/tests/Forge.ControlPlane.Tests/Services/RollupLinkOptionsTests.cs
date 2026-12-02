using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class RollupLinkOptionsTests
{
    [Fact]
    public void BothLinks_AreOffByDefault()
    {
        var options = new RollupLinkOptions();

        Assert.Null(options.GrafanaUrl);
        Assert.Null(options.PowerBiUrl);
    }

    [Theory]
    [InlineData("https://grafana.example.test/d/forge")]
    [InlineData("HTTPS://grafana.example.test:8443/path?view=one#panel")]
    public void AnAbsoluteHttpsUrl_IsKept(string configured)
    {
        var options = new RollupLinkOptions { GrafanaUrl = configured, PowerBiUrl = configured };
        var logger = new RecordingLogger<RollupLinkOptions>();

        new RollupLinkOptionsSetup(logger).PostConfigure(null, options);

        Assert.Equal(configured, options.GrafanaUrl);
        Assert.Equal(configured, options.PowerBiUrl);
        Assert.Empty(logger.Entries);
    }

    [Theory]
    [InlineData("http://example.test/report")]
    [InlineData("/relative/report")]
    [InlineData("javascript:alert(1)")]
    [InlineData("https://")]
    [InlineData("https://user:password@example.test/report")]
    public void AnythingButAnAbsoluteCredentialFreeHttpsUrl_IsIgnoredWithOneWarning(string configured)
    {
        var options = new RollupLinkOptions { PowerBiUrl = configured };
        var logger = new RecordingLogger<RollupLinkOptions>();

        new RollupLinkOptionsSetup(logger).PostConfigure(null, options);

        Assert.Null(options.PowerBiUrl);
        var warning = Assert.Single(logger.Entries);
        Assert.Equal(LogLevel.Warning, warning.Level);
        Assert.Contains("Rollups:PowerBiUrl", warning.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(configured, warning.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void EachInvalidLink_GetsOneIndependentWarning_WithoutChangingTheOtherLink()
    {
        var options = new RollupLinkOptions
        {
            GrafanaUrl = "http://grafana.example.test",
            PowerBiUrl = "https://powerbi.example.test/report",
        };
        var logger = new RecordingLogger<RollupLinkOptions>();

        new RollupLinkOptionsSetup(logger).PostConfigure(null, options);

        Assert.Null(options.GrafanaUrl);
        Assert.Equal("https://powerbi.example.test/report", options.PowerBiUrl);
        Assert.Single(logger.Entries);
    }
}
