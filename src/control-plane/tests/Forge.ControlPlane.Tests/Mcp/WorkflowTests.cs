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
/// The MCP workflows, run against the in-memory services: each one works on ordinary input, and on failure
/// or cancellation undoes exactly what it created, logging any undo it can't complete.
/// </summary>
public sealed class WorkflowTests
{
    private readonly CellService _cells = new(TimeProvider.System);
    private readonly PluginService _plugins = new(TimeProvider.System);
    private readonly ForgeEventHub _hub = TestEventHub.Create();
    private readonly CustomerService _customers;
    private readonly RecoveryService _recovery;
    private readonly DrValidationService _dr;

    public WorkflowTests()
    {
        _customers = new CustomerService(_cells, new PermissiveDirectoryValidator(), TimeProvider.System);
        _recovery = new RecoveryService(_cells, TimeProvider.System);
        _dr = new DrValidationService(_cells, TimeProvider.System, simulateDrills: true);
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // ── workflow_incident_response ─────────────────────────────────────────

    [Fact]
    public async Task IncidentResponse_ProvisionsARecoveryCell_AndCompletesTheCleanRoom()
    {
        var customer = await CreateCustomerAsync("Contoso");

        var result = await IncidentResponseWorkflow.Execute(
            _customers, _cells, _recovery, _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-1", customerId: customer.Id, region: "eastus2", ct: Ct);

        Assert.Equal("succeeded", result.Status);
        var cell = Assert.Single(await _cells.ListAsync(ct: Ct));
        Assert.Equal((customer.Id, "eastus2", CellType.RecoveryTwinEphemeral), (cell.CustomerId, cell.Region, cell.Type));
        var session = Assert.Single(await _recovery.ListAllAsync(Ct));
        Assert.Equal((cell.Id, "completed"), (session.CellId, session.Status));
        Assert.True(Report(result).GetProperty("cellCreated").GetBoolean());
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task IncidentResponse_OnFailure_ClosesTheCleanRoom_AndDeletesOnlyACellItCreated(bool useExistingCell)
    {
        var customer = await CreateCustomerAsync("Contoso");
        var existing = useExistingCell
            ? await _cells.CreateAsync(customer.Id, "westus3", CellType.RecoveryTwinPersistent, "standard", Ct)
            : null;
        var recovery = RecoveryFailingAtRestorePoint();

        var result = await IncidentResponseWorkflow.Execute(
            _customers, _cells, recovery, _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-2", customerId: customer.Id, region: "eastus2", cellId: existing?.Id, ct: Ct);

        Assert.Equal("failed", result.Status);
        Assert.Equal(ServiceErrors.UnexpectedMessage, result.ErrorMessage); // the vendor's own text stays in the log
        Assert.Equal("failed", Assert.Single(await _recovery.ListAllAsync(Ct)).Status);
        string[] expectedCells = existing is null ? [] : [existing.Id];
        Assert.Equal(expectedCells, (await _cells.ListAsync(ct: Ct)).Select(c => c.Id));
    }

    [Fact]
    public async Task IncidentResponse_RejectsAnUnknownCustomer_WithoutCreatingACell()
    {
        var result = await IncidentResponseWorkflow.Execute(
            _customers, _cells, _recovery, _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-3", customerId: "cust-nobody", region: "eastus2", ct: Ct);

        Assert.Equal("failed", result.Status);
        Assert.Contains("Customer 'cust-nobody' not found", result.ErrorMessage);
        Assert.Empty(await _cells.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task IncidentResponse_RejectsACellOfAnotherCustomer()
    {
        var contoso = await CreateCustomerAsync("Contoso");
        var fabrikam = await CreateCustomerAsync("Fabrikam");
        var fabrikamCell = await _cells.CreateAsync(fabrikam.Id, "westeurope", CellType.RecoveryTwinPersistent, "standard", Ct);

        var result = await IncidentResponseWorkflow.Execute(
            _customers, _cells, _recovery, _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-4", customerId: contoso.Id, cellId: fabrikamCell.Id, ct: Ct);

        Assert.Equal("failed", result.Status);
        Assert.Contains($"belongs to customer '{fabrikam.Id}'", result.ErrorMessage);
        Assert.Empty(await _recovery.ListAllAsync(Ct));
        Assert.NotNull(await _cells.GetByIdAsync(fabrikamCell.Id, Ct));
    }

    [Fact]
    public async Task IncidentResponse_NeedsARegionOrACell()
    {
        var customer = await CreateCustomerAsync("Contoso");

        var result = await IncidentResponseWorkflow.Execute(
            _customers, _cells, _recovery, _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-5", customerId: customer.Id, ct: Ct);

        Assert.Equal("failed", result.Status);
        Assert.Contains("Give either region", result.ErrorMessage);
    }

    // ── workflow_dr_drill ──────────────────────────────────────────────────

    [Fact]
    public async Task DrDrill_RunsWithItsDefaultProfile_AndDestroysTheEphemeralCell()
    {
        var (customer, source) = await CustomerWithCellAsync();

        var result = await DrValidationDrillWorkflow.Execute(
            _cells, _dr, _hub, new RecordingLogger<DrValidationDrillWorkflow>(),
            cellId: source.Id, region: "eastus2", customerId: customer.Id, ct: Ct);

        Assert.Equal("succeeded", result.Status);
        Assert.Equal(DrTestProfiles.Full, Report(result).GetProperty("testProfile").GetString());
        Assert.Equal("completed", StepStatus(result, "chaos-inject"));
        Assert.Equal([source.Id], (await _cells.ListAsync(ct: Ct)).Select(c => c.Id));
    }

    [Theory]
    [InlineData(DrTestProfiles.Smoke, "skipped")]
    [InlineData(DrTestProfiles.Minimal, "skipped")]
    [InlineData(DrTestProfiles.Chaos, "completed")]
    [InlineData("FULL", "completed")]
    public async Task DrDrill_RunsChaosInjectionOnlyForProfilesThatIncludeIt(string profile, string chaosStep)
    {
        var (customer, source) = await CustomerWithCellAsync();

        var result = await DrValidationDrillWorkflow.Execute(
            _cells, _dr, _hub, new RecordingLogger<DrValidationDrillWorkflow>(),
            cellId: source.Id, region: "eastus2", customerId: customer.Id, testProfile: profile, ct: Ct);

        Assert.Equal("succeeded", result.Status);
        Assert.Equal(chaosStep, StepStatus(result, "chaos-inject"));
    }

    [Theory]
    [InlineData("standard")]
    [InlineData("comprehensive")]
    public async Task DrDrill_RejectsAnUnknownProfile_BeforeCreatingAnything(string profile)
    {
        var (customer, source) = await CustomerWithCellAsync();

        var result = await DrValidationDrillWorkflow.Execute(
            _cells, _dr, _hub, new RecordingLogger<DrValidationDrillWorkflow>(),
            cellId: source.Id, region: "eastus2", customerId: customer.Id, testProfile: profile, ct: Ct);

        Assert.Equal("failed", result.Status);
        Assert.Contains($"Valid values: {DrTestProfiles.Names}", result.ErrorMessage);
        Assert.Equal([source.Id], (await _cells.ListAsync(ct: Ct)).Select(c => c.Id));
    }

    [Fact]
    public async Task DrDrill_RejectsASourceCellOfAnotherCustomer()
    {
        var (_, source) = await CustomerWithCellAsync();
        var other = await CreateCustomerAsync("Northwind");

        var result = await DrValidationDrillWorkflow.Execute(
            _cells, _dr, _hub, new RecordingLogger<DrValidationDrillWorkflow>(),
            cellId: source.Id, region: "eastus2", customerId: other.Id, ct: Ct);

        Assert.Equal("failed", result.Status);
        Assert.Contains("belongs to customer", result.ErrorMessage);
        Assert.Single(await _cells.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task DrDrill_DestroysTheEphemeralCell_WhenTheRunFails()
    {
        var (customer, source) = await CustomerWithCellAsync();
        var dr = new Mock<IDrValidationService>();
        dr.Setup(d => d.TriggerAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Restore job rejected"));

        var result = await DrValidationDrillWorkflow.Execute(
            _cells, dr.Object, _hub, new RecordingLogger<DrValidationDrillWorkflow>(),
            cellId: source.Id, region: "eastus2", customerId: customer.Id, ct: Ct);

        Assert.Equal("failed", result.Status);
        Assert.Equal([source.Id], (await _cells.ListAsync(ct: Ct)).Select(c => c.Id));
    }

    // ── workflow_full_onboarding ───────────────────────────────────────────

    [Fact]
    public async Task Onboarding_CreatesOneOnboardedCustomer_WithOneCellAndItsPlugin()
    {
        var result = await RunOnboardingAsync(_plugins, new RecordingLogger<FullOnboardingWorkflow>());

        Assert.Equal("succeeded", result.Status);
        var customer = Assert.Single(await _customers.ListAsync(Ct));
        Assert.True(customer.IsOnboarded);
        var cell = Assert.Single(await _cells.ListAsync(ct: Ct));
        Assert.Equal((customer.Id, "westeurope"), (cell.CustomerId, cell.Region));
        Assert.Equal(cell.Id, Assert.Single(await _plugins.ListAsync(ct: Ct)).CellId);
        Assert.Equal(cell.Region, Report(result).GetProperty("region").GetString());
    }

    [Fact]
    public async Task Onboarding_RemovesEverythingItCreated_WhenAStepFails()
    {
        var failure = new InvalidOperationException("Partner API refused the connection");
        var plugins = PluginsFailingTheConnectionTest(failure);
        var logger = new RecordingLogger<FullOnboardingWorkflow>();

        var result = await RunOnboardingAsync(plugins.Object, logger);

        Assert.Equal("failed", result.Status);
        Assert.Empty(await _customers.ListAsync(Ct));
        Assert.Empty(await _cells.ListAsync(ct: Ct));
        Assert.Empty(await _plugins.ListAsync(ct: Ct));
        // Every undo worked, so the failure itself is the only thing logged.
        var entry = Assert.Single(logger.Entries);
        Assert.Equal(LogLevel.Error, entry.Level);
        Assert.Same(failure, entry.Exception);
    }

    [Fact]
    public async Task Onboarding_RemovesEverythingItCreated_WhenCancelled()
    {
        var plugins = PluginsFailingTheConnectionTest(new OperationCanceledException());

        await Assert.ThrowsAsync<OperationCanceledException>(
            () => RunOnboardingAsync(plugins.Object, new RecordingLogger<FullOnboardingWorkflow>()));

        Assert.Empty(await _customers.ListAsync(Ct));
        Assert.Empty(await _cells.ListAsync(ct: Ct));
        Assert.Empty(await _plugins.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task Rollback_LogsAnUndoThatFails_AndStillRunsTheRest()
    {
        var plugins = PluginsFailingTheConnectionTest(new InvalidOperationException("Partner API refused the connection"));
        plugins.Setup(p => p.UnregisterAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Plugin host unreachable"));
        var logger = new RecordingLogger<FullOnboardingWorkflow>();

        var result = await RunOnboardingAsync(plugins.Object, logger);

        Assert.Equal("failed", result.Status);
        var warning = Assert.Single(logger.Entries, e => e.Level == LogLevel.Warning);
        Assert.Contains("unregister plugin", warning.Message);
        Assert.IsType<InvalidOperationException>(warning.Exception);
        Assert.Empty(await _cells.ListAsync(ct: Ct));
        Assert.Empty(await _customers.ListAsync(Ct));
    }

    // ── workflow_plugin_rollout ────────────────────────────────────────────

    [Fact]
    public async Task Rollout_DeploysOncePerCell_AcrossItsStages()
    {
        var cells = await CreateCellsAsync(5);

        var result = await RunRolloutAsync(_plugins, targetFilter: "Provisioning");

        Assert.Equal("succeeded", result.Status);
        Assert.Equal(["rollout-10pct", "rollout-50pct", "rollout-100pct"], result.Steps.Where(s => s.StepName.StartsWith("rollout-", StringComparison.Ordinal)).Select(s => s.StepName));
        Assert.Equal(cells.Select(c => c.Id).Order(), (await _plugins.ListAsync(ct: Ct)).Select(p => p.CellId).Order());
        Assert.Equal(5, Report(result).GetProperty("deployed").GetInt32());
    }

    [Fact]
    public async Task Rollout_SkipsCellsThatAlreadyRunThePlugin()
    {
        var cells = await CreateCellsAsync(4);
        await _plugins.RegisterAsync(cells[0].Id, "tailspin", PluginStage.Scan, Ct);
        await _plugins.RegisterAsync(cells[1].Id, "tailspin", PluginStage.Scan, Ct);

        var result = await RunRolloutAsync(_plugins, targetFilter: "all");

        Assert.Equal("succeeded", result.Status);
        var report = Report(result);
        Assert.Equal((2, 2), (report.GetProperty("deployed").GetInt32(), report.GetProperty("alreadyDeployed").GetInt32()));
        foreach (var cell in cells)
        {
            Assert.Single(await _plugins.ListAsync(cell.Id, Ct));
        }
    }

    [Theory]
    [InlineData("actve")]
    [InlineData("99")]
    public async Task Rollout_RejectsAFilterThatIsNotAStatus_WithoutDeployingAnything(string filter)
    {
        await CreateCellsAsync(3);

        var result = await RunRolloutAsync(_plugins, targetFilter: filter);

        Assert.Equal("failed", result.Status);
        Assert.Contains($"Unknown CELL status '{filter}'", result.ErrorMessage);
        Assert.Empty(await _plugins.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task Rollout_UnregistersWhatItDeployed_WhenAStageFailsItsHealthCheck()
    {
        await CreateCellsAsync(5);
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .Returns((string? cellId, CancellationToken ct) => _plugins.ListAsync(cellId, ct));
        plugins.Setup(p => p.RegisterAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<PluginStage>(), It.IsAny<CancellationToken>()))
            .Returns((string cellId, string partner, PluginStage stage, CancellationToken ct) => _plugins.RegisterAsync(cellId, partner, stage, ct));
        plugins.Setup(p => p.UnregisterAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .Returns((string pluginId, CancellationToken ct) => _plugins.UnregisterAsync(pluginId, ct));
        var healthChecks = 0;
        plugins.Setup(p => p.GetHealthAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .Returns(async (string pluginId, CancellationToken ct) =>
            {
                var plugin = await _plugins.GetHealthAsync(pluginId, ct);
                return ++healthChecks == 1 ? plugin : plugin! with { Status = "degraded" };
            });

        var result = await RunRolloutAsync(plugins.Object, targetFilter: "Provisioning");

        Assert.Equal("failed", result.Status);
        Assert.Contains("rollout-10pct health check failed", result.ErrorMessage);
        Assert.Empty(await _plugins.ListAsync(ct: Ct));
    }

    // ── health gates: a workflow that changes state records the assessment it verifies with ───────────────

    [Fact]
    public async Task Onboarding_RecordsTheNewCellsHealth()
    {
        var result = await RunOnboardingAsync(_plugins, new RecordingLogger<FullOnboardingWorkflow>());

        Assert.Equal("succeeded", result.Status);
        var cell = Assert.Single(await _cells.ListAsync(ct: Ct));
        Assert.NotNull(cell.HealthScore);
        Assert.NotNull(cell.LastHealthCheck);
    }

    [Fact]
    public async Task IncidentResponse_RecordsTheRecoveryCellsHealth()
    {
        var customer = await CreateCustomerAsync("Contoso");

        var result = await IncidentResponseWorkflow.Execute(
            _customers, _cells, _recovery, _hub, new RecordingLogger<IncidentResponseWorkflow>(),
            incidentId: "INC-H", customerId: customer.Id, region: "eastus2", ct: Ct);

        Assert.Equal("succeeded", result.Status);
        var cell = Assert.Single(await _cells.ListAsync(ct: Ct));
        Assert.NotNull(cell.HealthScore);
        Assert.NotNull(cell.LastHealthCheck);
    }

    [Fact]
    public async Task Rollout_RecordsEachTargetCellsHealth()
    {
        var cells = await CreateCellsAsync(3);

        var result = await RunRolloutAsync(_plugins, targetFilter: "Provisioning");

        Assert.Equal("succeeded", result.Status);
        foreach (var cell in cells)
        {
            Assert.NotNull((await _cells.GetByIdAsync(cell.Id, Ct))!.LastHealthCheck);
        }
    }

    [Fact]
    public async Task DriftRemediation_RecordsTheCellsHealth_OnceItHasApplied()
    {
        var (_, cell) = await CustomerWithCellAsync();
        var manifests = new Mock<IManifestService>();
        manifests.Setup(m => m.DiffAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new { differences = 1 });
        manifests.Setup(m => m.ValidateAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new { IsValid = true });

        var result = await DriftRemediationWorkflow.Execute(
            _cells, manifests.Object, _hub, new RecordingLogger<DriftRemediationWorkflow>(),
            cell.Id, "mfst-baseline", "mfst-current", dryRun: false, ct: Ct);

        Assert.Equal("succeeded", result.Status);
        Assert.NotNull((await _cells.GetByIdAsync(cell.Id, Ct))!.LastHealthCheck);
    }

    // ── helpers ────────────────────────────────────────────────────────────

    private Task<Customer> CreateCustomerAsync(string name) =>
        _customers.CreateAsync(name, "Gold", "us", "saas-managed", $"admin@{name.ToLowerInvariant()}.com", Ct);

    private async Task<(Customer Customer, Cell Cell)> CustomerWithCellAsync()
    {
        var customer = await CreateCustomerAsync("Contoso");
        var cell = await _cells.CreateAsync(customer.Id, "westus3", CellType.RecoveryTwinPersistent, "standard", Ct);
        return (customer, cell);
    }

    private async Task<List<Cell>> CreateCellsAsync(int count)
    {
        var customer = await CreateCustomerAsync("Contoso");
        var regions = new[] { "eastus2", "westus3", "westeurope", "uksouth", "australiaeast" };
        var cells = new List<Cell>();
        for (var i = 0; i < count; i++)
        {
            cells.Add(await _cells.CreateAsync(customer.Id, regions[i % regions.Length], CellType.ValidationTwin, "standard", Ct));
        }

        return cells;
    }

    private Task<WorkflowResult> RunOnboardingAsync(IPluginService plugins, ILogger<FullOnboardingWorkflow> logger) =>
        FullOnboardingWorkflow.Execute(
            _customers, _cells, plugins, _hub, logger,
            name: "Fabrikam", domain: "fabrikam.com", region: "westeurope", tier: "Gold", dataResidency: "eu", ct: Ct);

    private Task<WorkflowResult> RunRolloutAsync(IPluginService plugins, string targetFilter) =>
        PluginRolloutWorkflow.Execute(
            _cells, plugins, _hub, new RecordingLogger<PluginRolloutWorkflow>(),
            partnerName: "tailspin", stage: "Scan", targetFilter: targetFilter, ct: Ct);

    /// <summary>The real plugin service, except that the connection test throws <paramref name="failure"/>.</summary>
    private Mock<IPluginService> PluginsFailingTheConnectionTest(Exception failure)
    {
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.RegisterAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<PluginStage>(), It.IsAny<CancellationToken>()))
            .Returns((string cellId, string partner, PluginStage stage, CancellationToken ct) => _plugins.RegisterAsync(cellId, partner, stage, ct));
        plugins.Setup(p => p.TestConnectionAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(failure);
        plugins.Setup(p => p.UnregisterAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .Returns((string pluginId, CancellationToken ct) => _plugins.UnregisterAsync(pluginId, ct));
        return plugins;
    }

    /// <summary>The real recovery service, except that restore-point selection throws.</summary>
    private IRecoveryService RecoveryFailingAtRestorePoint()
    {
        var recovery = new Mock<IRecoveryService>();
        recovery.Setup(r => r.ActivateCleanRoomAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .Returns((string cellId, string reason, CancellationToken ct) => _recovery.ActivateCleanRoomAsync(cellId, reason, ct));
        recovery.Setup(r => r.SelectRestorePointAsync(It.IsAny<string>(), It.IsAny<DateTimeOffset?>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Backup vendor API unavailable"));
        recovery.Setup(r => r.AbortAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .Returns((string sessionId, CancellationToken ct) => _recovery.AbortAsync(sessionId, ct));
        return recovery.Object;
    }

    private static JsonElement Report(WorkflowResult result) => JsonSerializer.SerializeToElement(result.Report);

    private static string StepStatus(WorkflowResult result, string step) =>
        Assert.Single(result.Steps, s => s.StepName == step).Status;
}
