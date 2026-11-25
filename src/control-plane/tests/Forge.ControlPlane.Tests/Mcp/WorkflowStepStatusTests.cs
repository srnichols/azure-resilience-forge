using System.Text.Json;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Mcp.Workflows;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Events;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// How each workflow records the gates it passes, as the status of a step in its result: a region that is full, a smoke
/// test below the bar, a CELL that was already there, a canary or a stage that isn't healthy, a drift check that finds
/// nothing, a dry run, and the per-CELL status of the health audit. The other workflow tests assert the overall result,
/// so the step-status assertions keep a shared status constant from masking a wrong transition.
/// </summary>
public sealed class WorkflowStepStatusTests
{
    private readonly CellService _cells = new(TimeProvider.System);
    private readonly PluginService _plugins = new(TimeProvider.System);
    private readonly ForgeEventHub _hub = TestEventHub.Create();
    private readonly CustomerService _customers;
    private readonly RecoveryService _recovery;
    private readonly DrValidationService _dr;

    public WorkflowStepStatusTests()
    {
        _customers = new CustomerService(_cells, new PermissiveDirectoryValidator(), TimeProvider.System);
        _recovery = new RecoveryService(_cells, TimeProvider.System);
        _dr = new DrValidationService(_cells, TimeProvider.System, simulateDrills: true);
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // ── workflow_full_onboarding ───────────────────────────────────────────

    [Theory]
    [InlineData(12, 95.0, WorkflowStepStatus.Completed, WorkflowStepStatus.Completed)]
    [InlineData(1, 95.0, WorkflowStepStatus.Completed, WorkflowStepStatus.Completed)]
    [InlineData(0, 95.0, WorkflowStepStatus.RegionFull, WorkflowStepStatus.Completed)]
    [InlineData(12, 80.0, WorkflowStepStatus.Completed, WorkflowStepStatus.Completed)]
    [InlineData(12, 79.9, WorkflowStepStatus.Completed, WorkflowStepStatus.Degraded)]
    public async Task Onboarding_RecordsAFullRegionAndALowSmokeScore_AndStillSucceeds(int available, double health, string capacityStep, string smokeStep)
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.GetCapacityAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new CellCapacity("westeurope", available, 50, 50 - available, 0));
        cells.Setup(c => c.AssessHealthAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(Score(health));

        var result = await RunOnboardingAsync(cells.Object);

        Assert.Equal("succeeded", result.Status);
        Assert.Equal(capacityStep, StepStatus(result, "check-capacity"));
        Assert.Equal(smokeStep, StepStatus(result, "smoke-test"));
    }

    [Fact]
    public async Task Onboarding_ConfiguresTheLaunchPartnersIngestPlugin()
    {
        var result = await RunOnboardingAsync(_cells);

        Assert.Equal("succeeded", result.Status);
        var plugin = Assert.Single(await _plugins.ListAsync(ct: Ct));
        Assert.Equal((PartnerKeys.Litware, PluginStage.Ingest), (plugin.PartnerName, plugin.Stage));
    }

    // ── workflow_incident_response ─────────────────────────────────────────

    [Theory]
    [InlineData(false, WorkflowStepStatus.Completed)]
    [InlineData(true, WorkflowStepStatus.ExistingCell)]
    public async Task IncidentResponse_RecordsWhetherItUsedTheCallersCell(bool useExistingCell, string expected)
    {
        var customer = await CreateCustomerAsync();
        var existing = useExistingCell
            ? await _cells.CreateAsync(customer.Id, "westus3", CellType.RecoveryTwinPersistent, "standard", Ct)
            : null;

        var result = await IncidentResponseWorkflow.Execute(
            _customers, _cells, _recovery, _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-1", customerId: customer.Id, region: "eastus2", cellId: existing?.Id, ct: Ct);

        Assert.Equal("succeeded", result.Status);
        Assert.Equal(expected, StepStatus(result, "prepare-recovery-cell"));
    }

    // ── workflow_plugin_rollout ────────────────────────────────────────────

    [Fact]
    public async Task Rollout_RecordsACanaryThatIsNotHealthyAsFailed_AndRollsNothingOut()
    {
        await CreateCellsAsync(3);
        var plugins = PluginsAnsweringHealthWith((_, plugin) => plugin with { Status = PluginStatus.Degraded });

        var result = await RunRolloutAsync(plugins.Object);

        Assert.Equal("failed", result.Status);
        Assert.Equal(WorkflowStepStatus.Failed, StepStatus(result, "canary-health-check"));
        Assert.DoesNotContain(result.Steps, step => step.StepName.StartsWith("rollout-", StringComparison.Ordinal));
        Assert.Empty(await _plugins.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task Rollout_RecordsAStageWithAnUnhealthyPluginAsDegraded_AndStopsThere()
    {
        await CreateCellsAsync(5);
        var plugins = PluginsAnsweringHealthWith((check, plugin) => check == 1 ? plugin : plugin with { Status = PluginStatus.Degraded });

        var result = await RunRolloutAsync(plugins.Object);

        Assert.Equal("failed", result.Status);
        Assert.Equal(WorkflowStepStatus.Completed, StepStatus(result, "canary-health-check"));
        Assert.Equal(WorkflowStepStatus.Degraded, StepStatus(result, "rollout-10pct"));
        Assert.DoesNotContain(result.Steps, step => step.StepName == "rollout-50pct");
    }

    [Fact]
    public async Task Rollout_ADryRun_RecordsItsStagedRolloutAsSkipped()
    {
        await CreateCellsAsync(3);

        var result = await RunRolloutAsync(_plugins, dryRun: true);

        Assert.Equal("succeeded", result.Status);
        Assert.Equal(WorkflowStepStatus.Completed, StepStatus(result, "canary-health-check"));
        Assert.Equal(WorkflowStepStatus.SkippedDryRun, StepStatus(result, "staged-rollout"));
    }

    // ── workflow_drift_remediation ─────────────────────────────────────────

    [Theory]
    [InlineData(false, true, WorkflowStepStatus.NoDrift, null)]
    [InlineData(true, true, WorkflowStepStatus.Completed, WorkflowStepStatus.SkippedDryRun)]
    [InlineData(true, false, WorkflowStepStatus.Completed, WorkflowStepStatus.Completed)]
    public async Task DriftRemediation_RecordsWhetherTheManifestsDiffer_AndWhetherItApplied(bool differ, bool dryRun, string detectStep, string? applyStep)
    {
        var customer = await CreateCustomerAsync();
        var cell = await _cells.CreateAsync(customer.Id, "westus3", CellType.RecoveryTwinPersistent, "standard", Ct);
        var manifests = new Mock<IManifestService>();
        // The diff is declared non-null, but the workflow reads a null as "nothing differs".
        manifests.Setup(m => m.DiffAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(differ ? new { differences = 1 } : null!);
        manifests.Setup(m => m.ValidateAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new { IsValid = true });

        var result = await DriftRemediationWorkflow.Execute(
            _cells, manifests.Object, _hub, new RecordingLogger<DriftRemediationWorkflow>(),
            cell.Id, "mfst-baseline", "mfst-current", dryRun: dryRun, ct: Ct);

        Assert.Equal("succeeded", result.Status);
        Assert.Equal(detectStep, StepStatus(result, "detect-drift"));
        Assert.Equal(applyStep, result.Steps.SingleOrDefault(step => step.StepName == "apply")?.Status);
        Assert.Equal(differ, Report(result).GetProperty("hasDrift").GetBoolean());
    }

    // ── workflow_health_audit ──────────────────────────────────────────────

    [Fact]
    public async Task HealthAudit_ReportsEachCellAsHealthyOrDegradedAgainstTheThreshold_AndCountsItsHealthyPlugins()
    {
        var customer = await CreateCustomerAsync();
        var strong = await _cells.CreateAsync(customer.Id, "eastus2", CellType.ValidationTwin, "standard", Ct);
        var onTheLine = await _cells.CreateAsync(customer.Id, "westus3", CellType.ValidationTwin, "standard", Ct);
        var weak = await _cells.CreateAsync(customer.Id, "westeurope", CellType.ValidationTwin, "standard", Ct);
        _plugins.SeedPlugin(Plugin("plg-1", strong.Id, PluginStage.Ingest, PluginStatus.Healthy));
        _plugins.SeedPlugin(Plugin("plg-2", strong.Id, PluginStage.Scan, PluginStatus.Degraded));
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync(new[] { strong, onTheLine, weak });
        cells.Setup(c => c.GetHealthAsync(strong.Id, It.IsAny<CancellationToken>())).ReturnsAsync(Score(95));
        cells.Setup(c => c.GetHealthAsync(onTheLine.Id, It.IsAny<CancellationToken>())).ReturnsAsync(Score(70));
        cells.Setup(c => c.GetHealthAsync(weak.Id, It.IsAny<CancellationToken>())).ReturnsAsync(Score(69.9));

        var result = await HealthAuditWorkflow.Execute(
            cells.Object, _plugins, _dr, _hub, new RecordingLogger<HealthAuditWorkflow>(), threshold: 70, ct: Ct);

        Assert.Equal("succeeded", result.Status);
        var report = Report(result);
        var reported = report.GetProperty("cells").EnumerateArray().ToDictionary(cell => cell.GetProperty("cellId").GetString()!);
        Assert.Equal("healthy", reported[strong.Id].GetProperty("status").GetString());
        Assert.Equal("healthy", reported[onTheLine.Id].GetProperty("status").GetString()); // a score at the threshold passes
        Assert.Equal("degraded", reported[weak.Id].GetProperty("status").GetString());
        Assert.Equal(
            (2, 1),
            (reported[strong.Id].GetProperty("pluginCount").GetInt32(), reported[strong.Id].GetProperty("healthyPlugins").GetInt32()));
        Assert.Equal(1, report.GetProperty("degradedCount").GetInt32());
    }

    // ── helpers ────────────────────────────────────────────────────────────

    private Task<Customer> CreateCustomerAsync() =>
        _customers.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.com", Ct);

    private async Task CreateCellsAsync(int count)
    {
        var customer = await CreateCustomerAsync();
        var regions = new[] { "eastus2", "westus3", "westeurope", "uksouth", "australiaeast" };
        for (var i = 0; i < count; i++)
        {
            await _cells.CreateAsync(customer.Id, regions[i % regions.Length], CellType.ValidationTwin, "standard", Ct);
        }
    }

    private Task<WorkflowResult> RunOnboardingAsync(ICellService cells) =>
        FullOnboardingWorkflow.Execute(
            _customers, cells, _plugins, _hub, new RecordingLogger<FullOnboardingWorkflow>(),
            name: "Fabrikam", domain: "fabrikam.com", region: "westeurope", tier: "Gold", dataResidency: "eu", ct: Ct);

    private Task<WorkflowResult> RunRolloutAsync(IPluginService plugins, bool dryRun = false) =>
        PluginRolloutWorkflow.Execute(
            _cells, plugins, _hub, new RecordingLogger<PluginRolloutWorkflow>(),
            partnerName: "tailspin", stage: "Scan", targetFilter: "Provisioning", dryRun: dryRun, ct: Ct);

    /// <summary>The real plugin service, except that each health check is answered by <paramref name="answer"/>, given the check's number (1 is the canary's).</summary>
    private Mock<IPluginService> PluginsAnsweringHealthWith(Func<int, PluginInstance, PluginInstance> answer)
    {
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .Returns((string? cellId, CancellationToken ct) => _plugins.ListAsync(cellId, ct));
        plugins.Setup(p => p.RegisterAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<PluginStage>(), It.IsAny<CancellationToken>()))
            .Returns((string cellId, string partner, PluginStage stage, CancellationToken ct) => _plugins.RegisterAsync(cellId, partner, stage, ct));
        plugins.Setup(p => p.UnregisterAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .Returns((string pluginId, CancellationToken ct) => _plugins.UnregisterAsync(pluginId, ct));
        var checks = 0;
        plugins.Setup(p => p.GetHealthAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .Returns(async (string pluginId, CancellationToken ct) => answer(++checks, (await _plugins.GetHealthAsync(pluginId, ct))!));
        return plugins;
    }

    private static CellHealthScore Score(double overall) => new(overall, overall, overall, overall, DateTimeOffset.UtcNow);

    private static PluginInstance Plugin(string id, string cellId, PluginStage stage, string status) => new()
    {
        Id = id,
        CellId = cellId,
        PartnerName = PartnerKeys.Litware,
        Stage = stage,
        Status = status,
    };

    private static JsonElement Report(WorkflowResult result) => JsonSerializer.SerializeToElement(result.Report);

    private static string StepStatus(WorkflowResult result, string step) =>
        Assert.Single(result.Steps, s => s.StepName == step).Status;
}
