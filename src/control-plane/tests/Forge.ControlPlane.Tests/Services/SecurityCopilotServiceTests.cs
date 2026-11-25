using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Events;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Covers the demo Security Copilot service (Station 3 FORENSICS): deterministic
/// investigation plus pipeline event emission without provisioned Security Compute Units.
/// </summary>
public class SecurityCopilotServiceTests
{
    private static DemoSecurityCopilotService CreateSut(ForgeEventHub hub) =>
        new(hub, NullLogger<DemoSecurityCopilotService>.Instance, TimeProvider.System);

    private static ForgeEventHub CreateHub() => TestEventHub.Create();

    [Fact]
    public async Task InvestigateAsync_ReturnsCannedInvestigation()
    {
        var sut = CreateSut(CreateHub());

        var result = await sut.InvestigateAsync("inc-001", ct: TestContext.Current.CancellationToken);

        Assert.Equal("inc-001", result.IncidentId);
        Assert.Equal("demo-canned", result.GeneratedBy);
        Assert.InRange(result.ConfidencePercent, 0, 100);
        Assert.False(string.IsNullOrWhiteSpace(result.Summary));
        Assert.False(string.IsNullOrWhiteSpace(result.LikelyRootCause));
        Assert.False(string.IsNullOrWhiteSpace(result.RecommendedRecoveryPriority));
    }

    [Fact]
    public async Task InvestigateAsync_IncludesContextWhenProvided()
    {
        var sut = CreateSut(CreateHub());

        var result = await sut.InvestigateAsync("inc-002", "CELL 7D-dev-001, risky sign-in", TestContext.Current.CancellationToken);

        Assert.Contains("CELL 7D-dev-001, risky sign-in", result.Summary);
    }

    [Fact]
    public async Task InvestigateAsync_BroadcastsForensicsEvent()
    {
        var hub = CreateHub();
        TaskEvent? captured = null;
        void Handler(TaskEvent e) => captured = e;
        hub.EventBroadcast += Handler;

        try
        {
            var sut = CreateSut(hub);
            await sut.InvestigateAsync("inc-003", ct: TestContext.Current.CancellationToken);
        }
        finally
        {
            hub.EventBroadcast -= Handler;
        }

        Assert.NotNull(captured);
        Assert.Equal("forensics.copilot.investigation.completed", captured!.Type);
        Assert.Equal("security-copilot", captured.Source);
    }

    [Fact]
    public async Task InvestigateAsync_RejectsEmptyIncidentId()
    {
        var sut = CreateSut(CreateHub());

        await Assert.ThrowsAsync<ArgumentException>(() => sut.InvestigateAsync("", ct: TestContext.Current.CancellationToken));
    }
}
