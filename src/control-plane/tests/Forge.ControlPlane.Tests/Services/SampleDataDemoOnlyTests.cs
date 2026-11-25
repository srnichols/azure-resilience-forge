using Forge.ControlPlane.Mcp.Tools;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The agent catalog, the Memory Explorer and the Security Copilot service start from sample entries or a canned
/// investigation. That is honest in demo mode and nowhere else: a deployment that isn't a demo must not list agents,
/// audit entries, thoughts or an investigation that nobody recorded, so only the demo host gets them.
/// </summary>
public sealed class SampleDataDemoOnlyTests
{
    private const string Incident = "incident-1";

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task TheDemoHost_HoldsSampleAgentsMemoryAndACannedInvestigation()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        var agents = factory.Services.GetRequiredService<IAgentCatalogService>();
        var memory = factory.Services.GetRequiredService<IMemoryExplorerService>();
        var copilot = factory.Services.GetRequiredService<ISecurityCopilotService>();

        Assert.NotEmpty(await agents.ListAgentsAsync(Ct));
        Assert.NotEmpty(await agents.ListConfirmationsAsync(Ct));
        Assert.NotEmpty(await agents.GetRecentAuditAsync(ct: Ct));
        Assert.NotEmpty(await memory.ListNamespacesAsync(Ct));
        Assert.NotEmpty(await memory.SearchAsync(ct: Ct));
        Assert.NotEmpty(await memory.ListQuarantineAsync(Ct));
        Assert.Equal("demo-canned", (await copilot.InvestigateAsync(Incident, ct: Ct)).GeneratedBy);
    }

    [Fact]
    public async Task ARealDeployment_HoldsNoSampleData_AndRefusesAnInvestigation()
    {
        await using var factory = TestHosts.RealDeployment();
        var agents = factory.Services.GetRequiredService<IAgentCatalogService>();
        var memory = factory.Services.GetRequiredService<IMemoryExplorerService>();
        var copilot = factory.Services.GetRequiredService<ISecurityCopilotService>();

        Assert.Empty(await agents.ListAgentsAsync(Ct));
        Assert.Empty(await agents.ListConfirmationsAsync(Ct));
        Assert.Empty(await agents.GetRecentAuditAsync(ct: Ct));
        Assert.Empty(await memory.ListNamespacesAsync(Ct));
        Assert.Empty(await memory.SearchAsync(ct: Ct));
        Assert.Empty(await memory.ListQuarantineAsync(Ct));
        var (backlogCount, oldestAge) = await memory.GetQuarantineBacklogAsync(Ct);
        Assert.Equal(0, backlogCount);
        Assert.Null(oldestAge);

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => copilot.InvestigateAsync(Incident, ct: Ct));
        Assert.Equal(UnavailableSecurityCopilotService.Refusal, refusal.Message);
    }

    [Fact]
    public async Task TheForensicsTool_RefusesOutsideDemoMode_AndAnswersInIt()
    {
        await using var real = TestHosts.RealDeployment();
        await Assert.ThrowsAsync<BusinessRuleException>(() =>
            ForensicsTools.Investigate(real.Services.GetRequiredService<ISecurityCopilotService>(), Incident, ct: Ct));

        await using var demo = TestHosts.Create("Staging", demoMode: true);
        var investigation = await ForensicsTools.Investigate(demo.Services.GetRequiredService<ISecurityCopilotService>(), Incident, ct: Ct);

        Assert.Equal(Incident, investigation.IncidentId);
    }

    [Fact]
    public async Task AServiceBuiltWithoutAskingForSamples_StartsEmpty()
    {
        var agents = new AgentCatalogService(TimeProvider.System);
        var memory = new MemoryExplorerViewService(TimeProvider.System);

        Assert.Empty(await agents.ListAgentsAsync(Ct));
        Assert.Empty(await memory.ListNamespacesAsync(Ct));
    }

    [Fact]
    public async Task AServiceBuiltToSeed_HoldsTheSamples()
    {
        var agents = new AgentCatalogService(TimeProvider.System, seedSampleData: true);
        var memory = new MemoryExplorerViewService(TimeProvider.System, seedSampleData: true);

        Assert.NotEmpty(await agents.ListAgentsAsync(Ct));
        Assert.NotEmpty(await memory.ListNamespacesAsync(Ct));
    }

    [Fact]
    public async Task TheInvestigationRefusal_StillChecksTheArgument()
    {
        var copilot = new UnavailableSecurityCopilotService();

        await Assert.ThrowsAsync<ArgumentException>(() => copilot.InvestigateAsync(" ", ct: Ct));
    }
}
