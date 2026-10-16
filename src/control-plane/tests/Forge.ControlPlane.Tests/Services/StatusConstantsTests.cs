using System.Reflection;
using Forge.ControlPlane.Mcp.Workflows;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The status and key strings the control plane types once (Batch 10c-3a / clean-code finding CC-6). They are stored
/// (Cosmos), returned by MCP and GraphQL and published to <c>/ws/events</c>, so a value that changes breaks callers
/// and stored data: each is pinned to its text here. The <c>All</c> lists the pages and the plugin service use must
/// hold every constant, and the plugin service must accept exactly the partner keys the wizard offers.
/// </summary>
public sealed class StatusConstantsTests
{
    public static TheoryData<string, string, string> WireValues => new()
    {
        { "PluginStatus.Healthy", PluginStatus.Healthy, "healthy" },
        { "PluginStatus.Degraded", PluginStatus.Degraded, "degraded" },
        { "PluginStatus.Failed", PluginStatus.Failed, "failed" },
        { "PluginStatus.Restarting", PluginStatus.Restarting, "restarting" },
        { "CleanRoomStatus.Activating", CleanRoomStatus.Activating, "activating" },
        { "CleanRoomStatus.Active", CleanRoomStatus.Active, "active" },
        { "CleanRoomStatus.Attesting", CleanRoomStatus.Attesting, "attesting" },
        { "CleanRoomStatus.Attested", CleanRoomStatus.Attested, "attested" },
        { "CleanRoomStatus.AttestationFailed", CleanRoomStatus.AttestationFailed, "attestation-failed" },
        { "CleanRoomStatus.Completed", CleanRoomStatus.Completed, "completed" },
        { "CleanRoomStatus.Failed", CleanRoomStatus.Failed, "failed" },
        { "EventSeverity.Info", EventSeverity.Info, "info" },
        { "EventSeverity.Warning", EventSeverity.Warning, "warning" },
        { "EventSeverity.Error", EventSeverity.Error, "error" },
        { "EventSeverity.Critical", EventSeverity.Critical, "critical" },
        { "ConfirmationStatus.Pending", ConfirmationStatus.Pending, "pending" },
        { "ConfirmationStatus.Approved", ConfirmationStatus.Approved, "approved" },
        { "ConfirmationStatus.Rejected", ConfirmationStatus.Rejected, "rejected" },
        { "PartnerKeys.Litware", PartnerKeys.Litware, "litware" },
        { "PartnerKeys.Tailspin", PartnerKeys.Tailspin, "tailspin" },
        { "PartnerKeys.Proseware", PartnerKeys.Proseware, "proseware" },
        { "PartnerKeys.Wingtip", PartnerKeys.Wingtip, "wingtip" },
        { "WorkflowStepStatus.Running", WorkflowStepStatus.Running, "running" },
        { "WorkflowStepStatus.Completed", WorkflowStepStatus.Completed, "completed" },
        { "WorkflowStepStatus.Degraded", WorkflowStepStatus.Degraded, "degraded" },
        { "WorkflowStepStatus.Failed", WorkflowStepStatus.Failed, "failed" },
        { "WorkflowStepStatus.Skipped", WorkflowStepStatus.Skipped, "skipped" },
        { "WorkflowStepStatus.SkippedDryRun", WorkflowStepStatus.SkippedDryRun, "skipped-dry-run" },
        { "WorkflowStepStatus.RegionFull", WorkflowStepStatus.RegionFull, "region-full" },
        { "WorkflowStepStatus.NoDrift", WorkflowStepStatus.NoDrift, "no-drift" },
        { "WorkflowStepStatus.ExistingCell", WorkflowStepStatus.ExistingCell, "existing-cell" },
        { "WorkflowStatus.Succeeded", WorkflowStatus.Succeeded, "succeeded" },
        { "WorkflowStatus.Failed", WorkflowStatus.Failed, "failed" },
    };

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Theory]
    [MemberData(nameof(WireValues))]
    public void AValue_IsStoredAndSerializedAsItsExactText(string name, string actual, string expected)
    {
        Assert.True(expected == actual, $"{name} is \"{actual}\", but callers and stored data know it as \"{expected}\".");
    }

    [Theory]
    [InlineData(typeof(PluginStatus))]
    [InlineData(typeof(EventSeverity))]
    [InlineData(typeof(PartnerKeys))]
    public void TheAllList_HoldsEveryConstantOfItsClass(Type holder)
    {
        var constants = holder
            .GetFields(BindingFlags.Public | BindingFlags.Static)
            .Where(field => field is { IsLiteral: true } && field.FieldType == typeof(string) && field.Name != "Names")
            .Select(field => (string)field.GetRawConstantValue()!)
            .Order(StringComparer.Ordinal);
        var all = (IReadOnlyList<string>)holder.GetProperty("All")!.GetValue(null)!;

        Assert.Equal(constants, all.Order(StringComparer.Ordinal));
    }

    [Fact]
    public void TheListsAreInTheOrderThePagesShowThem()
    {
        Assert.Equal(["healthy", "degraded", "failed", "restarting"], PluginStatus.All);
        Assert.Equal(["info", "warning", "error", "critical"], EventSeverity.All);
        Assert.Equal(["litware", "tailspin", "proseware", "wingtip"], PartnerKeys.All);
        Assert.Equal("litware, tailspin, proseware, wingtip", PartnerKeys.Names);
    }

    [Fact]
    public async Task ThePluginService_AcceptsEveryPartnerKey_InAnyCase_AndNamesThemWhenItRefusesAnother()
    {
        var plugins = new PluginService(TimeProvider.System);

        foreach (var key in PartnerKeys.All)
        {
            var registered = await plugins.RegisterAsync("cell-1", key.ToUpperInvariant(), PluginStage.Ingest, Ct);
            Assert.Equal(key, registered.PartnerName);
            Assert.Equal(PluginStatus.Healthy, registered.Status);
        }

        var refusal = await Assert.ThrowsAsync<ArgumentException>(() => plugins.RegisterAsync("cell-1", "acme", PluginStage.Scan, Ct));
        Assert.Equal("Unknown partner: 'acme'. Supported: litware, tailspin, proseware, wingtip.", refusal.Message);
    }

    [Fact]
    public void TheDemoData_UsesOnlyTheStatusesAndPartnersThatHaveConstants()
    {
        var scenarios = DemoScenarios.All(DateTimeOffset.UtcNow);

        var plugins = scenarios.SelectMany(s => s.Plugins).ToList();
        Assert.NotEmpty(plugins);
        Assert.All(plugins, plugin => Assert.Contains(plugin.Status, PluginStatus.All));
        Assert.All(plugins, plugin => Assert.Contains(plugin.PartnerName, PartnerKeys.All));

        var sessions = scenarios.SelectMany(s => s.Sessions).ToList();
        Assert.NotEmpty(sessions);
        string[] known =
        [
            CleanRoomStatus.Activating, CleanRoomStatus.Active, CleanRoomStatus.Attesting, CleanRoomStatus.Attested,
            CleanRoomStatus.AttestationFailed, CleanRoomStatus.Completed, CleanRoomStatus.Failed,
        ];
        Assert.All(sessions, session => Assert.Contains(session.Status, known));
    }
}
