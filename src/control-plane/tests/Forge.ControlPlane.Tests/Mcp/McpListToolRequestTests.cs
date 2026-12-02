using Forge.ControlPlane.Mcp;
using Forge.ControlPlane.Mcp.Tools;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// Two things about the list tools that a walk through the demo data can't prove (open item oi-paging). A page boundary
/// only means something over a stable order, and the services hand their items back in whatever order their
/// dictionaries use, so each tool puts its list in the order it states. And a tool checks its limit and cursor before
/// it reads its service, so a refused call costs the service nothing. Each test calls the tool directly: with a service
/// that answers out of order, or a strict one that fails the test the moment it is read.
/// </summary>
public sealed class McpListToolRequestTests
{
    private static readonly DateTimeOffset Noon = new(2026, 10, 14, 12, 0, 0, TimeSpan.Zero);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // ---- the order each tool states

    [Fact]
    public async Task CellList_IsOrderedById_WhateverOrderTheServiceUses()
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(null, It.IsAny<CancellationToken>())).ReturnsAsync([NewCell("cell-c"), NewCell("cell-a"), NewCell("cell-b")]);

        var page = await CellTools.ListCells(cells.Object, null, 25, null, Ct);

        Assert.Equal(["cell-a", "cell-b", "cell-c"], page.Items.Select(c => c.Id));
    }

    [Fact]
    public async Task CustomerList_IsOrderedById_WhateverOrderTheServiceUses()
    {
        var customers = new Mock<ICustomerService>();
        customers.Setup(c => c.ListAsync(It.IsAny<CancellationToken>())).ReturnsAsync([NewCustomer("cust-b"), NewCustomer("cust-c"), NewCustomer("cust-a")]);

        var page = await CustomerTools.ListCustomers(customers.Object, 25, null, Ct);

        Assert.Equal(["cust-a", "cust-b", "cust-c"], page.Items.Select(c => c.Id));
    }

    [Fact]
    public async Task PluginList_IsOrderedById_WhateverOrderTheServiceUses()
    {
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.ListAsync(null, It.IsAny<CancellationToken>())).ReturnsAsync([NewPlugin("plg-b"), NewPlugin("plg-a"), NewPlugin("plg-c")]);

        var page = await PluginTools.ListPlugins(plugins.Object, null, 25, null, Ct);

        Assert.Equal(["plg-a", "plg-b", "plg-c"], page.Items.Select(p => p.Id));
    }

    [Fact]
    public async Task CatalogLists_AreOrderedById_WhateverOrderTheServiceUses()
    {
        var catalog = new Mock<ICatalogService>();
        catalog.Setup(c => c.ListPartnersAsync(It.IsAny<CancellationToken>())).ReturnsAsync([NewPartner("ptnr-b"), NewPartner("ptnr-a")]);
        catalog.Setup(c => c.ListModulesAsync(null, It.IsAny<CancellationToken>())).ReturnsAsync([NewModule("mod-b"), NewModule("mod-c"), NewModule("mod-a")]);

        var partners = await CatalogTools.ListPartners(catalog.Object, 25, null, Ct);
        var modules = await CatalogTools.ListModules(catalog.Object, null, 25, null, Ct);

        Assert.Equal(["ptnr-a", "ptnr-b"], partners.Items.Select(p => p.Id));
        Assert.Equal(["mod-a", "mod-b", "mod-c"], modules.Items.Select(m => m.Id));
    }

    [Fact]
    public async Task ScanModuleList_IsOrderedById_WhateverOrderTheServiceUses_ByOrdinalComparison()
    {
        var catalog = new Mock<IScanCatalogService>();
        catalog.Setup(c => c.ListAsync(null, null, null, It.IsAny<CancellationToken>())).ReturnsAsync([NewScanModule("scan-b"), NewScanModule("scan-B"), NewScanModule("scan-c"), NewScanModule("scan-a")]);

        var page = await ScanTools.ListScanModules(catalog.Object, null, null, null, 25, null, Ct);

        // Ordinal, not the culture's order, which would put scan-a and scan-b before scan-B.
        Assert.Equal(["scan-B", "scan-a", "scan-b", "scan-c"], page.Items.Select(m => m.Id));
    }

    [Fact]
    public async Task StageModuleList_IsOrderedById_WhateverOrderTheServiceUses_ByOrdinalComparison()
    {
        var catalog = new Mock<IStageModuleCatalogService>();
        catalog.Setup(c => c.ListAsync(null, null, null, null, It.IsAny<CancellationToken>())).ReturnsAsync([NewStageModule("stage-b"), NewStageModule("stage-B"), NewStageModule("stage-c"), NewStageModule("stage-a")]);

        var page = await StageTools.ListStageModules(catalog.Object, null, null, null, null, 25, null, Ct);

        Assert.Equal(["stage-B", "stage-a", "stage-b", "stage-c"], page.Items.Select(m => m.Id));
    }

    [Fact]
    public async Task StageProfileResolve_IsOrderedById_WhateverOrderTheServiceUses()
    {
        var scenarios = new Mock<IScenarioService>();
        scenarios.Setup(s => s.ResolveStageProfileAsync("validation-twin", "scan", null, It.IsAny<CancellationToken>())).ReturnsAsync([NewProfileRow("row-c"), NewProfileRow("row-a"), NewProfileRow("row-b")]);

        var page = await StageTools.ResolveStageProfile(scenarios.Object, "validation-twin", "scan", null, 25, null, Ct);

        Assert.Equal(["row-a", "row-b", "row-c"], page.Items.Select(r => r.Id));
    }

    [Fact]
    public async Task DrRecoverabilityList_IsOrderedById_WhateverOrderTheServiceUses()
    {
        var results = new Mock<IStageResultsService>();
        results.Setup(r => r.ListRecoverabilityAsync(null, null, It.IsAny<CancellationToken>()))
            .ReturnsAsync(new StageResultsPage<RecoverabilityRow>([NewRecoverabilityRow("cell-b"), NewRecoverabilityRow("cell-c"), NewRecoverabilityRow("cell-a")], false, null, ScanResultsSources.Demo));

        var page = await DrTools.ListDrRecoverability(results.Object, null, null, 25, null, Ct);

        Assert.Equal(["cell-a", "cell-b", "cell-c"], page.Items.Select(r => r.Id));
    }

    [Fact]
    public async Task ScenarioList_IsOrderedById_WhateverOrderTheServiceUses()
    {
        var scenarios = new Mock<IScenarioService>();
        scenarios.Setup(s => s.ListAsync(It.IsAny<CancellationToken>())).ReturnsAsync([NewScenario("scn-b"), NewScenario("scn-c"), NewScenario("scn-a")]);

        var page = await ScenarioTools.ListScenarios(scenarios.Object, 25, null, Ct);

        Assert.Equal(["scn-a", "scn-b", "scn-c"], page.Items.Select(s => s.Id));
    }

    [Fact]
    public async Task DrHistory_IsNewestFirst_AndDrillsStartedTogetherComeInIdOrder()
    {
        var dr = new Mock<IDrValidationService>();
        dr.Setup(d => d.GetHistoryAsync("cell-1", IDrValidationService.MaxHistoryLimit, It.IsAny<CancellationToken>()))
            .ReturnsAsync([NewDrill("op-b", Noon), NewDrill("op-a", Noon), NewDrill("op-c", Noon.AddHours(1)), NewDrill("op-old", Noon.AddDays(-1))]);

        var page = await DrTools.GetDrHistory(dr.Object, "cell-1", 10, null, Ct);

        Assert.Equal(["op-c", "op-a", "op-b", "op-old"], page.Items.Select(o => o.Id));
    }

    [Fact]
    public async Task DrHistory_SaysWhenItStopsAtTheMostRecentHundred_AndOtherwiseSaysNothing()
    {
        var full = Enumerable.Range(0, IDrValidationService.MaxHistoryLimit).Select(i => NewDrill($"op-{i:000}", Noon.AddMinutes(-i))).ToArray();
        var dr = new Mock<IDrValidationService>();
        dr.Setup(d => d.GetHistoryAsync("cell-full", IDrValidationService.MaxHistoryLimit, It.IsAny<CancellationToken>())).ReturnsAsync(full);
        dr.Setup(d => d.GetHistoryAsync("cell-few", IDrValidationService.MaxHistoryLimit, It.IsAny<CancellationToken>())).ReturnsAsync(full.Take(3).ToArray());

        var capped = await DrTools.GetDrHistory(dr.Object, "cell-full", 10, null, Ct);
        var few = await DrTools.GetDrHistory(dr.Object, "cell-few", 10, null, Ct);

        Assert.Equal("History goes back at most 100 drills; older ones aren't returned.", capped.Message);
        Assert.Equal(100, capped.Total);
        Assert.Null(few.Message);
    }

    [Fact]
    public async Task PluginAudit_KeepsTheServicesNewestFirstOrder()
    {
        var newest = new PluginAuditEntry { Action = "restart-completed", Actor = "system", Timestamp = Noon.AddMinutes(1) };
        var older = new PluginAuditEntry { Action = "restarted", Actor = "system", Timestamp = Noon };
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.AuditAsync("plg-1", It.IsAny<CancellationToken>())).ReturnsAsync([newest, older]);

        var page = await PluginTools.AuditPlugin(plugins.Object, "plg-1", 25, null, Ct);

        Assert.Equal([newest, older], page.Items);
    }

    // ---- the request is checked before the service is read (a strict mock fails the test if it is)

    [Fact]
    public Task CellList_RefusesABadRequest_BeforeReadingAnyCell()
    {
        var cells = new Mock<ICellService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => CellTools.ListCells(cells.Object, null, limit, cursor, Ct));
    }

    [Fact]
    public Task CustomerList_RefusesABadRequest_BeforeReadingAnyCustomer()
    {
        var customers = new Mock<ICustomerService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => CustomerTools.ListCustomers(customers.Object, limit, cursor, Ct));
    }

    [Fact]
    public Task PluginList_RefusesABadRequest_BeforeReadingAnyPlugin()
    {
        var plugins = new Mock<IPluginService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => PluginTools.ListPlugins(plugins.Object, null, limit, cursor, Ct));
    }

    [Fact]
    public Task PluginAudit_RefusesABadRequest_BeforeReadingTheAuditTrail()
    {
        var plugins = new Mock<IPluginService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => PluginTools.AuditPlugin(plugins.Object, "plg-1", limit, cursor, Ct));
    }

    [Fact]
    public Task CatalogLists_RefuseABadRequest_BeforeReadingTheCatalog()
    {
        var catalog = new Mock<ICatalogService>(MockBehavior.Strict);
        return Task.WhenAll(
            AssertRefusedBeforeReading((limit, cursor) => CatalogTools.ListPartners(catalog.Object, limit, cursor, Ct)),
            AssertRefusedBeforeReading((limit, cursor) => CatalogTools.ListModules(catalog.Object, null, limit, cursor, Ct)));
    }

    [Fact]
    public Task DrHistory_RefusesABadRequest_BeforeReadingTheHistory()
    {
        var dr = new Mock<IDrValidationService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => DrTools.GetDrHistory(dr.Object, "cell-1", limit, cursor, Ct));
    }

    [Fact]
    public Task ScanModuleList_RefusesABadRequest_BeforeReadingTheCatalog()
    {
        var catalog = new Mock<IScanCatalogService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => ScanTools.ListScanModules(catalog.Object, "P1", null, null, limit, cursor, Ct));
    }

    [Fact]
    public Task StageModuleList_RefusesABadRequest_BeforeReadingTheCatalog()
    {
        var catalog = new Mock<IStageModuleCatalogService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => StageTools.ListStageModules(catalog.Object, "protect", null, null, null, limit, cursor, Ct));
    }

    [Fact]
    public Task StageProfileResolve_RefusesABadRequest_BeforeReadingTheProfile()
    {
        var scenarios = new Mock<IScenarioService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => StageTools.ResolveStageProfile(scenarios.Object, "validation-twin", "scan", null, limit, cursor, Ct));
    }

    [Fact]
    public Task DrRecoverabilityList_RefusesABadRequest_BeforeReadingTheResults()
    {
        var results = new Mock<IStageResultsService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => DrTools.ListDrRecoverability(results.Object, null, null, limit, cursor, Ct));
    }

    [Fact]
    public Task ScenarioList_RefusesABadRequest_BeforeReadingTheCatalog()
    {
        var scenarios = new Mock<IScenarioService>(MockBehavior.Strict);
        return AssertRefusedBeforeReading((limit, cursor) => ScenarioTools.ListScenarios(scenarios.Object, limit, cursor, Ct));
    }

    private static async Task AssertRefusedBeforeReading(Func<int, string?, Task> callTool)
    {
        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => callTool(0, null));
        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => callTool(McpPaging.MaxLimit + 1, null));
        await Assert.ThrowsAsync<ArgumentException>(() => callTool(10, "garbage"));
    }

    private static Cell NewCell(string id) => new()
    {
        Id = id,
        CustomerId = "cust-1",
        Region = "eastus2",
        Type = CellType.ValidationTwin,
        Status = CellStatus.Active,
        Size = "standard",
    };

    private static Customer NewCustomer(string id) => new()
    {
        Id = id,
        Name = id,
        Tier = RecoveryTier.Gold,
        DataResidency = "us",
        DeploymentModel = "saas-managed",
    };

    private static PluginInstance NewPlugin(string id) => new()
    {
        Id = id,
        CellId = "cell-1",
        PartnerName = "tailspin",
        Stage = PluginStage.Scan,
        Status = PluginStatus.Healthy,
    };

    private static CapabilityPartner NewPartner(string id) => new()
    {
        Id = id,
        Name = id,
        Tier = "standard",
        ContactEmail = "ops@example.com",
        Status = PartnerStatus.Active,
    };

    private static CapabilityModule NewModule(string id) => new()
    {
        Id = id,
        PartnerId = "ptnr-a",
        Name = id,
        Version = "1.0.0",
        Kind = "scan",
        ReviewStatus = ModuleReviewStatus.Submitted,
        AttachmentPoints = ["onScan"],
    };

    private static Operation NewDrill(string id, DateTimeOffset startedAt) => new()
    {
        Id = id,
        CellId = "cell-1",
        CustomerId = "cust-1",
        OperationType = "dr-scheduled-smoke",
        Status = OperationStatus.Succeeded,
        StartedAt = startedAt,
    };

    private static ScanModuleSummary NewScanModule(string id) => new()
    {
        Id = id,
        DisplayName = id,
        Priority = ScanPriorities.P1,
        Group = "core-security",
        Status = ScanModuleStatuses.Planned,
        Class = ScanModuleClasses.Malware,
        AppliesTo = [],
        Defaults = new Dictionary<string, ScanCellDefault>(),
        BillingModel = "none",
        PrerequisiteKinds = [],
    };

    private static StageModuleSummary NewStageModule(string id) => new()
    {
        Id = id,
        DisplayName = id,
        Stage = StageNames.All[0],
        Class = "check",
        Maturity = StageMaturities.Ga,
        Tier = ScanPriorities.P1,
        Group = "recoverability-surfaces",
        Status = ScanModuleStatuses.Available,
        Native = true,
        AppliesTo = [],
        Defaults = new Dictionary<string, ScanCellDefault>(),
        BillingModel = "none",
        PrerequisiteKinds = [],
    };

    private static StageProfileRow NewProfileRow(string id) => new()
    {
        Id = id,
        Stage = StageNames.All[4],
        Enabled = false,
        Mode = ScanModes.Advisory,
        Required = false,
        Options = new Dictionary<string, System.Text.Json.JsonElement>(),
        Source = StageProfileSources.Default,
        Class = "check",
        Recommended = false,
        Weight = 1,
    };

    private static RecoverabilityRow NewRecoverabilityRow(string id) => new()
    {
        Id = id,
        Kind = RecoverabilityKinds.Cell,
        Name = id,
        State = RecoverabilityStates.Proven,
        DataSource = ScanResultsSources.Demo,
    };

    private static ScenarioSummary NewScenario(string id) => new()
    {
        Id = id,
        Title = id,
        Purpose = "A scenario a test made.",
        AppliesTo = [ScanCellTypes.Forensic],
        Stages = [],
        ModuleCount = 0,
    };
}
