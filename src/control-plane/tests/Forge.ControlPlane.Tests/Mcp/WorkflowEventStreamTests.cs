using System.Text.Json;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Mcp.Workflows;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Events;
using Microsoft.Extensions.Logging;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// What every <c>/ws/events</c> subscriber sees from each MCP workflow (Batch 10c-2 / clean-code finding CC-5), in
/// order: a <c>workflow-step-completed</c> event as each step starts (with its index, name and a status of
/// <c>running</c>), then one <c>workflow-completed</c> or <c>workflow-failed</c> event. The six workflows share the
/// code that builds those events, so this pins the sequence, the source, the step names and indices, and the
/// properties of each payload, for the success paths and the failure paths of all six. A payload's properties are
/// listed in alphabetical order, and a few values that don't vary are shown (the code, the counts, the flags).
/// </summary>
public sealed class WorkflowEventStreamTests
{
    private const string IncidentResponse = "workflow_incident_response";
    private const string DrDrill = "workflow_dr_drill";
    private const string FullOnboarding = "workflow_full_onboarding";
    private const string PluginRollout = "workflow_plugin_rollout";
    private const string DriftRemediation = "workflow_drift_remediation";
    private const string HealthAudit = "workflow_health_audit";

    private static readonly string[] ValuesShown =
        ["errorCode", "stepsCompleted", "rollbackFailures", "deployedCount", "deployed", "partnerName", "incidentId", "dryRun", "hasDrift", "applied", "testProfile", "degradedCount"];

    private readonly CellService _cells = new(TimeProvider.System);
    private readonly PluginService _plugins = new(TimeProvider.System);
    private readonly ForgeEventHub _hub = TestEventHub.Create();
    private readonly List<TaskEvent> _events = [];
    private readonly CustomerService _customers;
    private readonly RecoveryService _recovery;
    private readonly DrValidationService _dr;

    public WorkflowEventStreamTests()
    {
        _customers = new CustomerService(_cells, new PermissiveDirectoryValidator(), TimeProvider.System);
        _recovery = new RecoveryService(_cells, TimeProvider.System);
        _dr = new DrValidationService(_cells, TimeProvider.System);
        _hub.EventBroadcast += _events.Add;
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // ── workflow_full_onboarding ────────────────────────────────────────────

    [Fact]
    public async Task Onboarding_Success_AnnouncesSixStepsThenTheReport()
    {
        await RunOnboardingAsync(_plugins);

        AssertStream(FullOnboarding,
            "step 1 check-capacity running",
            "step 2 create-customer running",
            "step 3 provision-cell running",
            "step 4 configure-plugins running",
            "step 5 test-connection running",
            "step 6 smoke-test running",
            "workflow-completed [cellId, customerId, healthScore, region, tier]");
    }

    [Fact]
    public async Task Onboarding_Failure_AnnouncesTheStepsReached_ThenTheFailureWithTheRollbackCount()
    {
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.RegisterAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<PluginStage>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Partner API refused the connection"));

        await RunOnboardingAsync(plugins.Object);

        AssertStream(FullOnboarding,
            "step 1 check-capacity running",
            "step 2 create-customer running",
            "step 3 provision-cell running",
            "step 4 configure-plugins running",
            "workflow-failed [error, errorCode, rollbackFailures, stepsCompleted] errorCode=INTERNAL_ERROR rollbackFailures=0 stepsCompleted=3");
    }

    [Fact]
    public async Task Onboarding_Cancelled_AnnouncesNoOutcome()
    {
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.RegisterAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<PluginStage>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new OperationCanceledException());

        await Assert.ThrowsAsync<OperationCanceledException>(() => RunOnboardingAsync(plugins.Object));

        AssertStream(FullOnboarding,
            "step 1 check-capacity running",
            "step 2 create-customer running",
            "step 3 provision-cell running",
            "step 4 configure-plugins running");
    }

    // ── workflow_incident_response ──────────────────────────────────────────

    [Fact]
    public async Task IncidentResponse_Success_AnnouncesSevenStepsThenTheReport()
    {
        var customer = await CreateCustomerAsync();

        await IncidentResponseWorkflow.Execute(
            _customers, _cells, _recovery, _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-1", customerId: customer.Id, region: "eastus2", ct: Ct);

        AssertStream(IncidentResponse,
            "step 1 triage-alert running",
            "step 2 prepare-recovery-cell running",
            "step 3 activate-clean-room running",
            "step 4 select-restore-point running",
            "step 5 attest running",
            "step 6 post-recovery-attestation running",
            "step 7 staging-gate running",
            "workflow-completed [cellId, customerId, incidentId, stagingPassed] incidentId=INC-1");
    }

    [Fact]
    public async Task IncidentResponse_Failure_AnnouncesTheStepsReached_ThenTheFailureWithTheIncident()
    {
        var customer = await CreateCustomerAsync();
        var recovery = new Mock<IRecoveryService>();
        recovery.Setup(r => r.ActivateCleanRoomAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Backup vendor API unavailable"));

        await IncidentResponseWorkflow.Execute(
            _customers, _cells, recovery.Object, _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-2", customerId: customer.Id, region: "eastus2", ct: Ct);

        AssertStream(IncidentResponse,
            "step 1 triage-alert running",
            "step 2 prepare-recovery-cell running",
            "step 3 activate-clean-room running",
            "workflow-failed [error, errorCode, incidentId, rollbackFailures, stepsCompleted] errorCode=INTERNAL_ERROR incidentId=INC-2 rollbackFailures=0 stepsCompleted=2");
    }

    // ── workflow_dr_drill ───────────────────────────────────────────────────

    [Fact]
    public async Task DrDrill_Success_AnnouncesSevenStepsThenTheReport()
    {
        var customer = await CreateCustomerAsync();
        var source = await _cells.CreateAsync(customer.Id, "westus3", CellType.RecoveryTwinPersistent, "standard", Ct);

        await DrValidationDrillWorkflow.Execute(
            _cells, _dr, _hub, new RecordingLogger<DrValidationDrillWorkflow>(),
            cellId: source.Id, region: "eastus2", customerId: customer.Id, ct: Ct);

        AssertStream(DrDrill,
            "step 1 select-cell running",
            "step 2 deploy-ephemeral running",
            "step 3 restore running",
            "step 4 smoke-test running",
            "step 5 chaos-inject running",
            "step 6 compute-score running",
            "step 7 destroy-ephemeral running",
            "workflow-completed [cellId, confidenceScore, rpoMinutes, rtoMinutes, testProfile] testProfile=full");
    }

    [Fact]
    public async Task DrDrill_Failure_AnnouncesTheStepsReached_ThenTheFailure()
    {
        var customer = await CreateCustomerAsync();
        var source = await _cells.CreateAsync(customer.Id, "westus3", CellType.RecoveryTwinPersistent, "standard", Ct);
        var dr = new Mock<IDrValidationService>();
        dr.Setup(d => d.TriggerAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Backup vendor API unavailable"));

        await DrValidationDrillWorkflow.Execute(
            _cells, dr.Object, _hub, new RecordingLogger<DrValidationDrillWorkflow>(),
            cellId: source.Id, region: "eastus2", customerId: customer.Id, ct: Ct);

        AssertStream(DrDrill,
            "step 1 select-cell running",
            "step 2 deploy-ephemeral running",
            "step 3 restore running",
            "workflow-failed [error, errorCode, stepsCompleted] errorCode=INTERNAL_ERROR stepsCompleted=2");
    }

    // ── workflow_plugin_rollout ─────────────────────────────────────────────

    [Fact]
    public async Task Rollout_Success_AnnouncesTheCanaryThreeStagesAndTheVerification()
    {
        await CreateCellsAsync(5);

        await RunRolloutAsync(_plugins, targetFilter: "Provisioning");

        AssertStream(PluginRollout,
            "step 1 select-targets running",
            "step 2 canary-deploy running",
            "step 3 canary-health-check running",
            "step 4 rollout-10pct running",
            "step 5 rollout-50pct running",
            "step 6 rollout-100pct running",
            "step 7 verify-all running",
            "workflow-completed [allHealthy, alreadyDeployed, deployed, partnerName, stage] deployed=5 partnerName=tailspin");
    }

    [Fact]
    public async Task Rollout_DryRun_StopsAfterTheCanary()
    {
        await CreateCellsAsync(3);

        await RunRolloutAsync(_plugins, targetFilter: "Provisioning", dryRun: true);

        AssertStream(PluginRollout,
            "step 1 select-targets running",
            "step 2 canary-deploy running",
            "step 3 canary-health-check running",
            "workflow-completed [canaryCellId, dryRun, partnerName, stage] dryRun=True partnerName=tailspin");
    }

    [Fact]
    public async Task Rollout_WithNothingToDo_StillAnnouncesItsCompletion()
    {
        // It used to announce nothing after its first step, so a subscriber never learned that the run was over.
        await RunRolloutAsync(_plugins, targetFilter: "Provisioning");

        AssertStream(PluginRollout,
            "step 1 select-targets running",
            "workflow-completed [alreadyDeployed, deployed, message, partnerName, stage, total] deployed=0 partnerName=tailspin");
    }

    [Fact]
    public async Task Rollout_Failure_AnnouncesTheStepsReached_ThenTheFailureWithWhatWasDeployed()
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Cosmos DB account rejected the request"));

        await PluginRolloutWorkflow.Execute(
            cells.Object, Mock.Of<IPluginService>(), _hub, new RecordingLogger<PluginRolloutWorkflow>(),
            partnerName: "tailspin", stage: "Scan", ct: Ct);

        AssertStream(PluginRollout,
            "step 1 select-targets running",
            "workflow-failed [deployedCount, error, errorCode, partnerName, rollbackFailures, stepsCompleted] deployedCount=0 errorCode=INTERNAL_ERROR partnerName=tailspin rollbackFailures=0 stepsCompleted=0");
    }

    [Fact]
    public async Task Rollout_WithAStageThatNamesNoMember_IsAnnouncedAsAFailure()
    {
        // It used to return the refusal without announcing it (or logging it), unlike every other failure.
        await PluginRolloutWorkflow.Execute(
            _cells, Mock.Of<IPluginService>(), _hub, new RecordingLogger<PluginRolloutWorkflow>(),
            partnerName: "tailspin", stage: "NoSuchStage", ct: Ct);

        AssertStream(PluginRollout,
            "workflow-failed [deployedCount, error, errorCode, partnerName, rollbackFailures, stepsCompleted] deployedCount=0 errorCode=VALIDATION partnerName=tailspin rollbackFailures=0 stepsCompleted=0");
    }

    // ── workflow_drift_remediation ──────────────────────────────────────────

    [Fact]
    public async Task Drift_WithNoDrift_AnnouncesOneStepThenTheReport()
    {
        var manifests = ManifestsReporting(drift: null);

        await RunDriftAsync(manifests, dryRun: true);

        AssertStream(DriftRemediation,
            "step 1 detect-drift running",
            "workflow-completed [cellId, hasDrift] hasDrift=False");
    }

    [Fact]
    public async Task Drift_DryRun_AnnouncesFourStepsThenTheReport()
    {
        var manifests = ManifestsReporting(drift: new { differences = 1 });

        await RunDriftAsync(manifests, dryRun: true);

        AssertStream(DriftRemediation,
            "step 1 detect-drift running",
            "step 2 classify-severity running",
            "step 3 validate-manifests running",
            "step 4 what-if running",
            "workflow-completed [cellId, driftDetected, dryRun] dryRun=True");
    }

    [Fact]
    public async Task Drift_Applied_AnnouncesSixStepsThenTheReport()
    {
        var manifests = ManifestsReporting(drift: new { differences = 1 });

        await RunDriftAsync(manifests, dryRun: false);

        AssertStream(DriftRemediation,
            "step 1 detect-drift running",
            "step 2 classify-severity running",
            "step 3 validate-manifests running",
            "step 4 what-if running",
            "step 5 apply running",
            "step 6 post-apply-health running",
            "workflow-completed [applied, cellId, healthScore] applied=True");
    }

    [Fact]
    public async Task Drift_Failure_AnnouncesTheStepsReached_ThenTheFailureWithTheCell()
    {
        var manifests = new Mock<IManifestService>();
        manifests.Setup(m => m.DiffAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Cosmos DB account rejected the request"));

        await DriftRemediationWorkflow.Execute(
            _cells, manifests.Object, _hub, new RecordingLogger<DriftRemediationWorkflow>(),
            "cell-1", "mfst-baseline", "mfst-current", dryRun: true, ct: Ct);

        AssertStream(DriftRemediation,
            "step 1 detect-drift running",
            "workflow-failed [cellId, error, errorCode, stepsCompleted] errorCode=INTERNAL_ERROR stepsCompleted=0");
        Assert.Equal("cell-1", JsonSerializer.SerializeToElement(_events[^1].Payload).GetProperty("cellId").GetString());
    }

    // ── workflow_health_audit ───────────────────────────────────────────────

    [Fact]
    public async Task HealthAudit_Success_AnnouncesFourStepsThenTheReport()
    {
        await CreateCellsAsync(2);

        await HealthAuditWorkflow.Execute(
            _cells, _plugins, _dr, _hub, new RecordingLogger<HealthAuditWorkflow>(), ct: Ct);

        AssertStream(HealthAudit,
            "step 1 list-cells running",
            "step 2 compute-health running",
            "step 3 identify-degraded running",
            "step 4 generate-recommendations running",
            "workflow-completed [degradedCount, threshold, totalCells] degradedCount=0");
    }

    [Fact]
    public async Task HealthAudit_Failure_AnnouncesTheStepsReached_ThenTheFailure()
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Cosmos DB account rejected the request"));

        await HealthAuditWorkflow.Execute(
            cells.Object, _plugins, _dr, _hub, new RecordingLogger<HealthAuditWorkflow>(), ct: Ct);

        AssertStream(HealthAudit,
            "step 1 list-cells running",
            "workflow-failed [error, errorCode, stepsCompleted] errorCode=INTERNAL_ERROR stepsCompleted=0");
    }

    [Fact]
    public async Task HealthAudit_WithAnInvalidThreshold_AnnouncesOnlyTheFailure()
    {
        await HealthAuditWorkflow.Execute(
            _cells, _plugins, _dr, _hub, new RecordingLogger<HealthAuditWorkflow>(), threshold: 150, ct: Ct);

        AssertStream(HealthAudit,
            "workflow-failed [error, errorCode, stepsCompleted] errorCode=VALIDATION stepsCompleted=0");
    }

    [Fact]
    public async Task HealthAudit_Cancelled_AnnouncesNoOutcome()
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new OperationCanceledException());

        await Assert.ThrowsAsync<OperationCanceledException>(() => HealthAuditWorkflow.Execute(
            cells.Object, _plugins, _dr, _hub, new RecordingLogger<HealthAuditWorkflow>(), ct: Ct));

        AssertStream(HealthAudit,
            "step 1 list-cells running");
    }

    // ── helpers ─────────────────────────────────────────────────────────────

    private void AssertStream(string workflow, params string[] expected)
    {
        Assert.All(_events, e => Assert.Equal(workflow, e.Source));
        Assert.All(_events, e => Assert.False(string.IsNullOrEmpty(e.Id)));
        Assert.Equal(expected, _events.Select(Summarize));
    }

    private static string Summarize(TaskEvent e)
    {
        var payload = JsonSerializer.SerializeToElement(e.Payload);
        if (e.Type == "workflow-step-completed")
        {
            Assert.Equal(e.Source, payload.GetProperty("workflowName").GetString());
            return $"step {payload.GetProperty("stepIndex").GetInt32()} {payload.GetProperty("stepName").GetString()} {payload.GetProperty("status").GetString()}";
        }

        var properties = payload.EnumerateObject().ToList();
        var names = string.Join(", ", properties.Select(p => p.Name).Order(StringComparer.Ordinal));
        var values = properties
            .Where(p => ValuesShown.Contains(p.Name))
            .OrderBy(p => p.Name, StringComparer.Ordinal)
            .Select(p => $"{p.Name}={p.Value}");
        return $"{e.Type} [{names}]{string.Concat(values.Select(v => " " + v))}";
    }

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

    private Task<WorkflowResult> RunOnboardingAsync(IPluginService plugins) =>
        FullOnboardingWorkflow.Execute(
            _customers, _cells, plugins, _hub, new RecordingLogger<FullOnboardingWorkflow>(),
            name: "Fabrikam", domain: "fabrikam.com", region: "westeurope", tier: "Gold", dataResidency: "eu", ct: Ct);

    private Task<WorkflowResult> RunRolloutAsync(IPluginService plugins, string targetFilter, bool dryRun = false) =>
        PluginRolloutWorkflow.Execute(
            _cells, plugins, _hub, new RecordingLogger<PluginRolloutWorkflow>(),
            partnerName: "tailspin", stage: "Scan", targetFilter: targetFilter, dryRun: dryRun, ct: Ct);

    private static IManifestService ManifestsReporting(object? drift)
    {
        var manifests = new Mock<IManifestService>();
        // DiffAsync is declared to return an object, but the workflow reads null as "no drift".
        manifests.Setup(m => m.DiffAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>())).ReturnsAsync(drift!);
        manifests.Setup(m => m.ValidateAsync(It.IsAny<string>(), It.IsAny<CancellationToken>())).ReturnsAsync(new { IsValid = true });
        return manifests.Object;
    }

    private async Task RunDriftAsync(IManifestService manifests, bool dryRun)
    {
        var customer = await CreateCustomerAsync();
        var cell = await _cells.CreateAsync(customer.Id, "westus3", CellType.RecoveryTwinPersistent, "standard", Ct);
        await DriftRemediationWorkflow.Execute(
            _cells, manifests, _hub, new RecordingLogger<DriftRemediationWorkflow>(),
            cell.Id, "mfst-baseline", "mfst-current", dryRun: dryRun, ct: Ct);
    }
}
