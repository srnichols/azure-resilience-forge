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
/// What a failed workflow tells its caller (Batch 10b-2 / arch-review finding A-8), for each of the six workflows,
/// in the result it returns and in the <c>workflow-failed</c> event every <c>/ws/events</c> subscriber receives. A
/// service's deliberate refusal comes through with its own message and stable code, and is logged as a warning.
/// Anything else (an exception that can carry endpoints and other internals) is replaced by a fixed message with the
/// <c>INTERNAL_ERROR</c> code, and is logged as an error with the exception, so the cause is still on record.
/// </summary>
public sealed class WorkflowFailureTests
{
    private const string IncidentResponse = "incident_response";
    private const string DrDrill = "dr_drill";
    private const string FullOnboarding = "full_onboarding";
    private const string PluginRollout = "plugin_rollout";
    private const string DriftRemediation = "drift_remediation";
    private const string HealthAudit = "health_audit";

    private const string InternalDetail = "connection to cosmos-forge-dev.documents.azure.com refused";
    private const string Refusal = "The reason it was refused.";

    private readonly CellService _cells = new(TimeProvider.System);
    private readonly CustomerService _customers;
    private readonly ForgeEventHub _hub = TestEventHub.Create();
    private readonly List<TaskEvent> _failedEvents = [];

    public WorkflowFailureTests()
    {
        _customers = new CustomerService(_cells, new PermissiveDirectoryValidator(), TimeProvider.System);
        _hub.EventBroadcast += e =>
        {
            if (e.Type == "workflow-failed")
            {
                _failedEvents.Add(e);
            }
        };
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private delegate Task<Run> FailingRun(Exception failure);

    [Theory]
    [InlineData(IncidentResponse)]
    [InlineData(DrDrill)]
    [InlineData(FullOnboarding)]
    [InlineData(PluginRollout)]
    [InlineData(DriftRemediation)]
    [InlineData(HealthAudit)]
    public async Task AnUnexpectedFailure_ReachesTheCallerAsAFixedMessage_AndIsLoggedAsAnError(string workflow)
    {
        var failure = new InvalidOperationException(InternalDetail);

        var run = await RunFailingAsync(workflow, failure);

        Assert.Equal("failed", run.Result.Status);
        Assert.Equal(ServiceErrors.UnexpectedCode, run.Result.ErrorCode);
        Assert.Equal(ServiceErrors.UnexpectedMessage, run.Result.ErrorMessage);
        AssertFailedEvent(ServiceErrors.UnexpectedCode, ServiceErrors.UnexpectedMessage);
        var entry = Assert.Single(run.Log, e => e.Level == LogLevel.Error);
        Assert.Same(failure, entry.Exception);
        Assert.DoesNotContain(run.Log, e => e.Level == LogLevel.Warning);
    }

    [Theory]
    [InlineData(IncidentResponse, typeof(NotFoundException), "NOT_FOUND")]
    [InlineData(DrDrill, typeof(BusinessRuleException), "BUSINESS_RULE")]
    [InlineData(FullOnboarding, typeof(ConflictException), "CONFLICT")]
    [InlineData(PluginRollout, typeof(DependencyUnavailableException), "UNAVAILABLE")]
    [InlineData(DriftRemediation, typeof(ArgumentException), "VALIDATION")]
    [InlineData(HealthAudit, typeof(NotFoundException), "NOT_FOUND")]
    public async Task ARefusal_ReachesTheCallerWithItsOwnMessageAndCode_AndIsLoggedAsAWarning(string workflow, Type refusalType, string code)
    {
        var refusal = (Exception)Activator.CreateInstance(refusalType, Refusal)!;

        var run = await RunFailingAsync(workflow, refusal);

        Assert.Equal("failed", run.Result.Status);
        Assert.Equal(code, run.Result.ErrorCode);
        Assert.Equal(Refusal, run.Result.ErrorMessage);
        AssertFailedEvent(code, Refusal);
        var entry = Assert.Single(run.Log, e => e.Level == LogLevel.Warning);
        Assert.Same(refusal, entry.Exception);
        Assert.Contains(code, entry.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(run.Log, e => e.Level >= LogLevel.Error);
    }

    [Fact]
    public async Task HealthAudit_ReportsACellItCantReach_WithoutTheCausesText()
    {
        var customer = await _customers.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.com", Ct);
        var cell = await _cells.CreateAsync(customer.Id, "eastus2", CellType.ValidationTwin, "standard", Ct);
        var failure = new InvalidOperationException(InternalDetail);
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync(new[] { cell });
        cells.Setup(c => c.GetHealthAsync(cell.Id, It.IsAny<CancellationToken>())).ThrowsAsync(failure);
        var logger = new RecordingLogger<HealthAuditWorkflow>();

        var result = await HealthAuditWorkflow.Execute(
            cells.Object, Mock.Of<IPluginService>(), Mock.Of<IDrValidationService>(), _hub, logger, ct: Ct);

        // One unreachable CELL doesn't fail the audit: it is reported, and the audit carries on.
        Assert.Equal("succeeded", result.Status);
        var unreachable = JsonSerializer.SerializeToElement(result.Report).GetProperty("cells").EnumerateArray().Single();
        Assert.Equal("unreachable", unreachable.GetProperty("status").GetString());
        Assert.Equal(ServiceErrors.UnexpectedMessage, unreachable.GetProperty("error").GetString());
        Assert.Equal(ServiceErrors.UnexpectedCode, unreachable.GetProperty("errorCode").GetString());
        Assert.DoesNotContain(InternalDetail, unreachable.ToString(), StringComparison.Ordinal);
        Assert.Same(failure, Assert.Single(logger.Entries, e => e.Level == LogLevel.Error).Exception);
    }

    [Theory]
    [InlineData("NoSuchStage")]
    [InlineData("99")] // a number that names no stage, which Enum.TryParse would have accepted
    [InlineData("1")]
    public async Task PluginRollout_RejectsAnUnknownStage_AsAValidationFailure(string stage)
    {
        var logger = new RecordingLogger<PluginRolloutWorkflow>();

        var result = await PluginRolloutWorkflow.Execute(
            _cells, Mock.Of<IPluginService>(), _hub, logger,
            partnerName: "tailspin", stage: stage, ct: Ct);

        Assert.Equal("failed", result.Status);
        Assert.Equal("VALIDATION", result.ErrorCode);
        var message = $"Invalid plugin stage '{stage}'. Valid values: Ingest, Scan, Forensics, Validate, Recover";
        Assert.Equal(message, result.ErrorMessage);
        // Like every other refusal: announced to /ws/events, and logged as a warning.
        AssertFailedEvent("VALIDATION", message);
        var entry = Assert.Single(logger.Entries, e => e.Level == LogLevel.Warning);
        Assert.Contains("VALIDATION", entry.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(logger.Entries, e => e.Level >= LogLevel.Error);
    }

    [Fact]
    public async Task FullOnboarding_WithAnUnknownRegion_IsAValidationFailure_AndCreatesNothing()
    {
        var result = await FullOnboardingWorkflow.Execute(
            _customers, _cells, Mock.Of<IPluginService>(), _hub, new RecordingLogger<FullOnboardingWorkflow>(),
            name: "Fabrikam", domain: "fabrikam.com", region: "mars", ct: Ct);

        Assert.Equal(("failed", "VALIDATION"), (result.Status, result.ErrorCode));
        Assert.Equal($"Unknown region 'mars'. Valid values: {CellRegions.Names}.", result.ErrorMessage);
        Assert.Empty(await _customers.ListAsync(Ct));
        Assert.Empty(await _cells.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task FullOnboarding_WithABlankName_SaysWhichArgumentIsMissing_InTheResultAndTheEvent()
    {
        var result = await FullOnboardingWorkflow.Execute(
            _customers, _cells, Mock.Of<IPluginService>(), _hub, new RecordingLogger<FullOnboardingWorkflow>(),
            name: "  ", domain: "fabrikam.com", region: "eastus2", ct: Ct);

        // The customer service's own guard clause refuses it, in the framework's wording, which names no argument without its suffix.
        Assert.Equal(("failed", "VALIDATION", "name is required."), (result.Status, result.ErrorCode, result.ErrorMessage));
        AssertFailedEvent("VALIDATION", "name is required.");
        Assert.Empty(await _customers.ListAsync(Ct));
    }

    [Fact]
    public async Task IncidentResponse_WithAnUnknownRegion_IsAValidationFailure_AndCreatesNoCell()
    {
        var customer = await _customers.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.com", Ct);

        var result = await IncidentResponseWorkflow.Execute(
            _customers, _cells, Mock.Of<IRecoveryService>(), _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-1", customerId: customer.Id, region: "mars", ct: Ct);

        Assert.Equal(("failed", "VALIDATION"), (result.Status, result.ErrorCode));
        Assert.Empty(await _cells.ListAsync(ct: Ct));
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(100.5)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task HealthAudit_WithAThresholdOutsideZeroToHundred_IsAValidationFailure(double threshold)
    {
        var result = await HealthAuditWorkflow.Execute(
            _cells, Mock.Of<IPluginService>(), Mock.Of<IDrValidationService>(), _hub, new RecordingLogger<HealthAuditWorkflow>(),
            threshold: threshold, ct: Ct);

        Assert.Equal(("failed", "VALIDATION"), (result.Status, result.ErrorCode));
        Assert.Equal("threshold must be between 0 and 100.", result.ErrorMessage);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(100)]
    public async Task HealthAudit_AcceptsTheEndsOfTheRange(double threshold)
    {
        var result = await HealthAuditWorkflow.Execute(
            _cells, Mock.Of<IPluginService>(), Mock.Of<IDrValidationService>(), _hub, new RecordingLogger<HealthAuditWorkflow>(),
            threshold: threshold, ct: Ct);

        Assert.Equal("succeeded", result.Status);
    }

    private Task<Run> RunFailingAsync(string workflow, Exception failure)
    {
        FailingRun run = workflow switch
        {
            IncidentResponse => RunIncidentResponseAsync,
            DrDrill => RunDrDrillAsync,
            FullOnboarding => RunOnboardingAsync,
            PluginRollout => RunPluginRolloutAsync,
            DriftRemediation => RunDriftRemediationAsync,
            HealthAudit => RunHealthAuditAsync,
            _ => throw new ArgumentOutOfRangeException(nameof(workflow), workflow, "Not one of the six workflows."),
        };
        return run(failure);
    }

    // Each runner makes one dependency of the workflow throw, and returns what the workflow logged.
    private async Task<Run> RunIncidentResponseAsync(Exception failure)
    {
        var customer = await _customers.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.com", Ct);
        var recovery = new Mock<IRecoveryService>();
        recovery.Setup(r => r.ActivateCleanRoomAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(failure);
        var logger = new RecordingLogger<IncidentResponseWorkflow>();

        var result = await IncidentResponseWorkflow.Execute(
            _customers, _cells, recovery.Object, _hub, logger,
            incidentId: "INC-1", customerId: customer.Id, region: "eastus2", ct: Ct);

        return new(result, logger.Entries);
    }

    private async Task<Run> RunDrDrillAsync(Exception failure)
    {
        var customer = await _customers.CreateAsync("Contoso", "Gold", "us", "saas-managed", "admin@contoso.com", Ct);
        var source = await _cells.CreateAsync(customer.Id, "westus3", CellType.RecoveryTwinPersistent, "standard", Ct);
        var dr = new Mock<IDrValidationService>();
        dr.Setup(d => d.TriggerAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(failure);
        var logger = new RecordingLogger<DrValidationDrillWorkflow>();

        var result = await DrValidationDrillWorkflow.Execute(
            _cells, dr.Object, _hub, logger,
            cellId: source.Id, region: "eastus2", customerId: customer.Id, ct: Ct);

        return new(result, logger.Entries);
    }

    private async Task<Run> RunOnboardingAsync(Exception failure)
    {
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.RegisterAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<PluginStage>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(failure);
        var logger = new RecordingLogger<FullOnboardingWorkflow>();

        var result = await FullOnboardingWorkflow.Execute(
            _customers, _cells, plugins.Object, _hub, logger,
            name: "Fabrikam", domain: "fabrikam.com", region: "westeurope", tier: "Gold", dataResidency: "eu", ct: Ct);

        return new(result, logger.Entries);
    }

    private async Task<Run> RunPluginRolloutAsync(Exception failure)
    {
        var cells = CellsFailingToList(failure);
        var logger = new RecordingLogger<PluginRolloutWorkflow>();

        var result = await PluginRolloutWorkflow.Execute(
            cells, Mock.Of<IPluginService>(), _hub, logger, partnerName: "tailspin", stage: "Scan", ct: Ct);

        return new(result, logger.Entries);
    }

    private async Task<Run> RunDriftRemediationAsync(Exception failure)
    {
        var manifests = new Mock<IManifestService>();
        manifests.Setup(m => m.DiffAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(failure);
        var logger = new RecordingLogger<DriftRemediationWorkflow>();

        var result = await DriftRemediationWorkflow.Execute(
            _cells, manifests.Object, _hub, logger, "cell-1", "mfst-baseline", "mfst-current", dryRun: true, ct: Ct);

        return new(result, logger.Entries);
    }

    private async Task<Run> RunHealthAuditAsync(Exception failure)
    {
        var cells = CellsFailingToList(failure);
        var logger = new RecordingLogger<HealthAuditWorkflow>();

        var result = await HealthAuditWorkflow.Execute(
            cells, Mock.Of<IPluginService>(), Mock.Of<IDrValidationService>(), _hub, logger, ct: Ct);

        return new(result, logger.Entries);
    }

    private static ICellService CellsFailingToList(Exception failure)
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ThrowsAsync(failure);
        return cells.Object;
    }

    private void AssertFailedEvent(string code, string message)
    {
        var failed = Assert.Single(_failedEvents);
        Assert.DoesNotContain(InternalDetail, JsonSerializer.Serialize(failed), StringComparison.Ordinal);
        var payload = JsonSerializer.SerializeToElement(failed.Payload);
        Assert.Equal(code, payload.GetProperty("errorCode").GetString());
        Assert.Equal(message, payload.GetProperty("error").GetString());
    }

    private sealed record Run(WorkflowResult Result, IReadOnlyCollection<(LogLevel Level, string Message, Exception? Exception)> Log);
}
