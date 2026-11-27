using Azure.Monitor.Query;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Services;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

public sealed class ScanResultsSourceSelectionTests
{
    [Fact]
    public void DemoRegistersNoLogsClient()
    {
        using var host = TestHosts.Create("Staging", demoMode: true);
        Assert.Equal(ScanResultsSources.Demo, host.Services.GetRequiredService<IScanResultsReader>().Source);
        Assert.Null(host.Services.GetService<LogsQueryClient>());
    }

    [Fact]
    public void UnconfiguredHostStartsWithoutLogsClient()
    {
        using var host = TestHosts.RealDeployment();
        Assert.Equal(ScanResultsSources.Unconfigured, host.Services.GetRequiredService<IScanResultsReader>().Source);
        Assert.Null(host.Services.GetService<LogsQueryClient>());
    }

    [Fact]
    public void WorkspaceHostRegistersWorkspaceReader()
    {
        using var host = TestHosts.RealDeployment().WithWebHostBuilder(builder =>
        {
            builder.UseSetting("ScanResults:WorkspaceId", Guid.NewGuid().ToString());
            builder.ConfigureTestServices(services =>
            {
                services.RemoveAll<LogsQueryClient>();
                services.AddSingleton<LogsQueryClient>(new LogsQueryScanResultsRunnerTests.FakeClient());
            });
        });
        Assert.Equal(ScanResultsSources.Workspace, host.Services.GetRequiredService<IScanResultsReader>().Source);
    }

    [Theory]
    [InlineData(true, "workspace", "ScanResults:Source 'workspace' can't be used while Forge:DemoMode is on. Turn demo mode off, or leave ScanResults:Source empty.")]
    [InlineData(false, "demo", "ScanResults:Source 'demo' needs Forge:DemoMode. Turn demo mode on, or use 'workspace'.")]
    public void ContradictorySourceFailsAtStartup(bool demo, string source, string message)
    {
        using var host = TestHosts.Create("Staging", demo).WithWebHostBuilder(builder => builder.UseSetting("ScanResults:Source", source));
        var error = Assert.Throws<InvalidOperationException>(() => host.Services);
        Assert.Equal(message, error.Message);
    }

    [Fact]
    public void ProductionStillRefusesDemo()
    {
        using var host = TestHosts.Create("Production", demoMode: true);
        Assert.Throws<InvalidOperationException>(() => host.Services);
    }

    [Theory]
    [InlineData("demo")]
    [InlineData("unconfigured")]
    [InlineData("workspace")]
    public void StartupLogsSourceWithoutWorkspaceId(string source)
    {
        var logs = new CapturedLogs();
        var workspace = Guid.NewGuid().ToString();
        using var host = (source == "demo" ? TestHosts.Create("Staging", true) : TestHosts.RealDeployment())
            .WithWebHostBuilder(builder =>
            {
                if (source == "workspace")
                {
                    builder.UseSetting("ScanResults:WorkspaceId", workspace);
                    builder.ConfigureTestServices(services =>
                    {
                        services.RemoveAll<LogsQueryClient>();
                        services.AddSingleton<LogsQueryClient>(new LogsQueryScanResultsRunnerTests.FakeClient());
                    });
                }
                builder.ConfigureLogging(logging => logging.AddProvider(logs));
            });
        Assert.Equal(source, host.Services.GetRequiredService<IScanResultsReader>().Source);
        Assert.Single(logs.Entries, entry => entry.Message == $"Scan results source is {source}.");
        Assert.Equal(source == "unconfigured" ? 1 : 0,
            logs.Entries.Count(entry => entry.Level == LogLevel.Warning &&
                entry.Message == "Recorded drill results are unavailable because no ScanResults workspace is configured."));
        Assert.DoesNotContain(logs.Entries, entry => entry.Message.Contains(workspace, StringComparison.Ordinal));
    }
}
