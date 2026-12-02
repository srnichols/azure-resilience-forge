using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Time.Testing;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The results read model: one service over the one results reader, with a labelled source on every page and row, no
/// fallback between sources (a host that is not a demo never serves a sample, and an outage is an outage and never an empty list), recorded
/// values shown as recorded, and a protected-but-never-proven count only where a posture measurement stands behind it.
/// </summary>
public sealed class StageResultsServiceTests
{
    private static readonly DateTimeOffset Noon = new(2026, 10, 22, 12, 0, 0, TimeSpan.Zero);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static StageResultsService Create(IScanResultsReader reader, ScanResultsOptions? options = null) =>
        new(reader, options ?? new ScanResultsOptions(), new DemoStageSamples(), new FakeTimeProvider(Noon));

    private static RecordedStageDrill Recorded(
        string id, string cell, string customer = "cust-a", string overall = ScanOverallResults.Pass, DateTimeOffset? at = null, bool met = true, int? protectedItems = null, int? neverDrilled = null) => new()
        {
            Drill = new RecordedDrill
            {
                ValidationId = id,
                CellId = cell,
                CustomerId = customer,
                OverallResult = overall,
                TimeGenerated = at ?? Noon,
                ConfidenceScore = 88,
                RTOTargetSeconds = 3600,
                RPOTargetSeconds = 900,
            },
            Rto = new RecordedMeasured { Basis = "rto-app", ValueSeconds = 1200, TargetSeconds = 3600, Verdict = met ? "met" : "missed", Source = "platform", Confidence = "high", Bound = "exact" },
            Rpo = new RecordedMeasured { Basis = "rpo", ValueSeconds = 300, TargetSeconds = 900, Verdict = "met", Source = "platform", Confidence = "high", Bound = "exact" },
            ScoreVersion = "2.0",
            Modules =
            [
                new RecordedStageModule
                {
                    Stage = "protect", Id = "recoverability-inventory", Version = "1.0.0", Mode = "advisory", State = "complete", Fraction = 1, PostureProtected = protectedItems, PostureNeverDrilled = neverDrilled,
                },
            ],
        };

    // ----- workspace -----

    [Fact]
    public async Task Workspace_MapsTheRecordedRowsToViews_AndLabelsThem()
    {
        var reader = new FakeReader(ScanResultsSources.Workspace)
        {
            Drills = { Recorded("val-1", "cell-a", protectedItems: 10, neverDrilled: 2), Recorded("val-2", "cell-b", "cust-b", ScanOverallResults.Fail, met: false) },
        };

        var page = await Create(reader).ListRecoverabilityAsync(ct: Ct);

        Assert.Equal(ScanResultsSources.Workspace, page.DataSource);
        Assert.Null(page.Message);
        Assert.False(page.HasMore);
        Assert.Equal(["cell-a", "cell-b"], page.Items.Select(row => row.Id));
        Assert.All(page.Items, row => Assert.Equal((ScanResultsSources.Workspace, RecoverabilityKinds.Cell), (row.DataSource, row.Kind)));
        Assert.Equal(("proven", 2, 88, "2.0"), (page.Items[0].State, page.Items[0].NeverProven, page.Items[0].Score, page.Items[0].ScoreVersion));
        Assert.Equal(("failing", null), (page.Items[1].State, page.Items[1].NeverProven));
        Assert.Equal(1200, page.Items[0].Rto!.ValueSeconds);
    }

    [Fact]
    public async Task Workspace_HasMore_WhenTheReaderStoppedAtItsMaxRows()
    {
        var options = new ScanResultsOptions { MaxRows = 3 };
        var full = new FakeReader(ScanResultsSources.Workspace) { Drills = { Recorded("val-1", "cell-a"), Recorded("val-2", "cell-b"), Recorded("val-3", "cell-c") } };
        var short_ = new FakeReader(ScanResultsSources.Workspace) { Drills = { Recorded("val-1", "cell-a"), Recorded("val-2", "cell-b") } };

        Assert.True((await Create(full, options).ListRecoverabilityAsync(ct: Ct)).HasMore);
        Assert.False((await Create(short_, options).ListRecoverabilityAsync(ct: Ct)).HasMore);
        Assert.Equal(3, Assert.Single(full.Queries).Limit);
        Assert.Null(Assert.Single(full.Queries).CellId);
    }

    [Fact]
    public async Task Workspace_NeverServesASample_EvenWhenNothingWasRecorded()
    {
        var reader = new FakeReader(ScanResultsSources.Workspace);
        var service = Create(reader);

        var page = await service.ListRecoverabilityAsync(ct: Ct);

        Assert.Empty(page.Items);
        Assert.Equal(StageResultsMessages.NoRecordedDrills, page.Message);
        Assert.Equal(ScanResultsSources.Workspace, page.DataSource);
        Assert.Null(await service.GetRunEvidenceAsync("op-001", Ct));
        var posture = await service.GetProtectionPostureAsync("cell-con-eus-01", Ct);
        Assert.Null(posture.Posture);
        Assert.Equal(ScanResultsSources.Workspace, posture.DataSource);
    }

    [Fact]
    public async Task Workspace_AnOutage_PropagatesAsAnOutage_NeverAsAnEmptyList()
    {
        var failure = new DependencyUnavailableException("Recorded drill results can't be read from the workspace (timeout).");
        var service = Create(new FakeReader(ScanResultsSources.Workspace) { Failure = failure });

        Assert.Same(failure, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.ListRecoverabilityAsync(ct: Ct)));
        Assert.Same(failure, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetRunEvidenceAsync("val-1", Ct)));
        Assert.Same(failure, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetProtectionPostureAsync("cell-a", Ct)));
    }

    [Fact]
    public async Task Workspace_FiltersByCustomerAndState()
    {
        var reader = new FakeReader(ScanResultsSources.Workspace)
        {
            Drills = { Recorded("val-1", "cell-a", "cust-a"), Recorded("val-2", "cell-b", "cust-b", ScanOverallResults.Fail), Recorded("val-3", "cell-c", "cust-a", ScanOverallResults.Fail) },
        };
        var service = Create(reader);

        Assert.Equal(["cell-a", "cell-c"], (await service.ListRecoverabilityAsync("cust-a", ct: Ct)).Items.Select(row => row.Id));
        Assert.Equal(["cell-b", "cell-c"], (await service.ListRecoverabilityAsync(state: "failing", ct: Ct)).Items.Select(row => row.Id));
        var none = await service.ListRecoverabilityAsync("cust-b", "proven", Ct);
        Assert.Empty(none.Items);
        Assert.Equal(StageResultsMessages.NoRowsMatch, none.Message);
        await Assert.ThrowsAsync<ArgumentException>(() => service.ListRecoverabilityAsync(state: "unproven", ct: Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => service.ListRecoverabilityAsync("not an id", ct: Ct));
    }

    [Fact]
    public async Task Workspace_RunEvidence_IsTheRecordedDrill_WithANullPointerAndTheMessageThatSaysWhy()
    {
        var reader = new FakeReader(ScanResultsSources.Workspace) { Drills = { Recorded("val-1", "cell-a") } };
        var service = Create(reader);

        var evidence = await service.GetRunEvidenceAsync("val-1", Ct);

        Assert.NotNull(evidence);
        Assert.Equal(("val-1", "cell-a", ScanResultsSources.Workspace), (evidence.OperationId, evidence.CellId, evidence.DataSource));
        Assert.Null(evidence.EvidenceBundle);
        Assert.Equal(StageResultsMessages.EvidencePointer, evidence.Message);
        Assert.Single(evidence.Modules);
        Assert.Null(await service.GetRunEvidenceAsync("val-unknown", Ct));
    }

    [Fact]
    public async Task Workspace_Posture_IsACountsOnlyView_WhenTheLatestDrillOfTheCellHoldsBothMeasurements()
    {
        var older = Recorded("val-old", "cell-a", at: Noon.AddDays(-1), protectedItems: 9, neverDrilled: 9);
        var latest = Recorded("val-new", "cell-a", at: Noon, protectedItems: 14, neverDrilled: 3);
        var service = Create(new FakeReader(ScanResultsSources.Workspace) { Drills = { older, latest } });

        var result = await service.GetProtectionPostureAsync("cell-a", Ct);

        Assert.Equal(ScanResultsSources.Workspace, result.DataSource);
        Assert.Null(result.Message);
        var posture = result.Posture!;
        Assert.Equal((14, 3), (posture.Items.Protected, posture.Items.NeverDrilled));
        Assert.Empty(posture.Vaults);
        Assert.Empty(posture.Findings);
        Assert.Null(posture.Scope);
    }

    [Theory]
    [InlineData(null, null)]
    [InlineData(10, null)]
    [InlineData(null, 3)]
    [InlineData(2, 3)]
    public async Task Workspace_Posture_IsNullWithAMessageThatNamesWhatIsMissing_WhenThereIsNoUsableMeasurement(int? protectedItems, int? neverDrilled)
    {
        var service = Create(new FakeReader(ScanResultsSources.Workspace) { Drills = { Recorded("val-1", "cell-a", protectedItems: protectedItems, neverDrilled: neverDrilled) } });

        var result = await service.GetProtectionPostureAsync("cell-a", Ct);

        Assert.Null(result.Posture);
        Assert.Equal(StageResultsMessages.NoPostureMeasurement, result.Message);
        Assert.Contains("posture measurement", result.Message, StringComparison.Ordinal);
        Assert.Contains("posture feed", result.Message, StringComparison.Ordinal);
        Assert.DoesNotContain("DC-", result.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task Workspace_Posture_ForACellWithNoRecordedDrill_SaysSo()
    {
        var result = await Create(new FakeReader(ScanResultsSources.Workspace)).GetProtectionPostureAsync("cell-z", Ct);

        Assert.Null(result.Posture);
        Assert.Equal(StageResultsMessages.NoDrillForCell, result.Message);
    }

    // ----- unconfigured -----

    [Fact]
    public async Task Unconfigured_ReturnsNoRowsAndTheMessageOfThePage_WithoutAskingTheReader()
    {
        var reader = new FakeReader(ScanResultsSources.Unconfigured) { Strict = true };
        var service = Create(reader);

        var page = await service.ListRecoverabilityAsync(ct: Ct);

        Assert.Empty(page.Items);
        Assert.False(page.HasMore);
        Assert.Equal("Recorded drill results aren't configured. Set ScanResults:WorkspaceId to read them from a Log Analytics workspace.", page.Message);
        Assert.Equal(ScanResultsSources.Unconfigured, page.DataSource);
        Assert.Null(await service.GetRunEvidenceAsync("val-1", Ct));
        var posture = await service.GetProtectionPostureAsync("cell-a", Ct);
        Assert.Null(posture.Posture);
        Assert.Equal(StageResultsMessages.Unconfigured, posture.Message);
        Assert.Equal(ScanResultsSources.Unconfigured, posture.DataSource);
        Assert.Equal(0, reader.Calls);
    }

    // ----- demo -----

    [Fact]
    public async Task Demo_ServesTheSampleFiles_EachRowLabelledDemo_WithoutAskingTheReader()
    {
        var reader = new FakeReader(ScanResultsSources.Demo) { Strict = true };
        var service = Create(reader);

        var page = await service.ListRecoverabilityAsync(ct: Ct);

        Assert.Equal(ScanResultsSources.Demo, page.DataSource);
        Assert.False(page.HasMore);
        Assert.All(page.Items, row => Assert.Equal(ScanResultsSources.Demo, row.DataSource));
        Assert.Equal(page.Items.Select(row => row.Id).Order(StringComparer.Ordinal), page.Items.Select(row => row.Id));
        var cells = page.Items.Where(row => row.Kind == RecoverabilityKinds.Cell).ToArray();
        var workloads = page.Items.Where(row => row.Kind == RecoverabilityKinds.Workload).ToArray();
        Assert.NotEmpty(cells);
        Assert.NotEmpty(workloads);
        Assert.Contains(workloads, row => row.State == RecoverabilityStates.NeverProven);
        Assert.DoesNotContain(cells, row => row.State == RecoverabilityStates.NeverProven);
        Assert.All(workloads, row => Assert.All(new object?[] { row.Score, row.Rto, row.Rpo, row.NeverProven }, value => Assert.Null(value)));
        Assert.Equal(0, reader.Calls);
    }

    [Fact]
    public async Task Demo_TheCountOfACellRow_IsTheNumberOfNeverProvenSampleItemsOfThatCell()
    {
        var page = await Create(new FakeReader(ScanResultsSources.Demo) { Strict = true }).ListRecoverabilityAsync(ct: Ct);

        foreach (var cell in page.Items.Where(row => row.Kind == RecoverabilityKinds.Cell))
        {
            var items = page.Items.Where(row => row.Kind == RecoverabilityKinds.Workload && row.CellId == cell.CellId).ToArray();
            Assert.Equal(items.Count(row => row.State == RecoverabilityStates.NeverProven), cell.NeverProven);
        }
    }

    [Fact]
    public async Task Demo_EverySampleDrill_IsASucceededDrillThatTheDemoScenariosSeed_OnTheSameCellAndCustomer()
    {
        var page = await Create(new FakeReader(ScanResultsSources.Demo) { Strict = true }).ListRecoverabilityAsync(ct: Ct);
        var seeded = DemoScenarios.All(Noon).SelectMany(scenario => scenario.Operations)
            .Where(operation => operation.Status == OperationStatus.Succeeded && operation.OperationType.StartsWith("dr-validation", StringComparison.Ordinal))
            .ToDictionary(operation => operation.Id, StringComparer.Ordinal);

        var cells = page.Items.Where(row => row.Kind == RecoverabilityKinds.Cell).ToArray();

        Assert.NotEmpty(cells);
        foreach (var row in cells)
        {
            Assert.True(seeded.TryGetValue(row.LastDrillId!, out var operation), $"{row.LastDrillId} is not a succeeded drill of the demo scenarios");
            Assert.Equal((operation.CellId, operation.CustomerId), (row.CellId, row.CustomerId));
        }
    }

    [Fact]
    public async Task Demo_RunEvidence_IsTheSampleDrill_AndAnUnknownIdHasNone()
    {
        var service = Create(new FakeReader(ScanResultsSources.Demo) { Strict = true });
        var drill = (await service.ListRecoverabilityAsync(ct: Ct)).Items.First(row => row.Kind == RecoverabilityKinds.Cell).LastDrillId!;

        var evidence = await service.GetRunEvidenceAsync(drill, Ct);

        Assert.NotNull(evidence);
        Assert.Equal((drill, ScanResultsSources.Demo), (evidence.OperationId, evidence.DataSource));
        Assert.Null(evidence.EvidenceBundle);
        Assert.Equal(StageResultsMessages.EvidencePointer, evidence.Message);
        Assert.NotEmpty(evidence.Modules);
        Assert.Null(await service.GetRunEvidenceAsync("op-unknown", Ct));
    }

    [Fact]
    public async Task Demo_Posture_IsTheSamplePosture_WithItsCappedListsAndTheSameCountsAsTheSampleDrill()
    {
        var service = Create(new FakeReader(ScanResultsSources.Demo) { Strict = true });
        var rows = (await service.ListRecoverabilityAsync(ct: Ct)).Items.Where(row => row.Kind == RecoverabilityKinds.Cell).ToArray();

        foreach (var row in rows)
        {
            var result = await service.GetProtectionPostureAsync(row.CellId!, Ct);

            Assert.Equal(ScanResultsSources.Demo, result.DataSource);
            var posture = result.Posture!;
            Assert.Equal(row.NeverProven, posture.Items.NeverDrilled);
            Assert.True(posture.Items.Protected >= posture.Items.NeverDrilled);
            Assert.True(posture.Vaults.Count <= StageViewLimits.Vaults);
            Assert.True(posture.Findings.Count <= StageViewLimits.Findings);
            Assert.NotNull(posture.Scope);
            Assert.StartsWith("sample", posture.Scope.SubscriptionId, StringComparison.Ordinal);
            Assert.All(posture.Scope.VaultIds ?? [], id => Assert.Contains(posture.Vaults, vault => vault.Id == id));
        }

        var unknown = await service.GetProtectionPostureAsync("cell-unknown", Ct);
        Assert.Null(unknown.Posture);
        Assert.Equal(ScanResultsSources.Demo, unknown.DataSource);
        Assert.False(string.IsNullOrEmpty(unknown.Message));
    }

    // ----- Wiring -----

    [Fact]
    public async Task TheDemoHost_ServesTheSamples_AndARealDeploymentWithNoWorkspace_ServesNoneAndSaysWhy()
    {
        await using var demo = TestHosts.Create("Staging", demoMode: true);
        var demoResults = demo.Services.GetRequiredService<IStageResultsService>();
        Assert.Equal(ScanResultsSources.Demo, demoResults.Source);
        Assert.NotEmpty((await demoResults.ListRecoverabilityAsync(ct: Ct)).Items);
        Assert.NotEmpty(demo.Services.GetRequiredService<IStageModuleCatalogService>().Modules);

        await using var real = TestHosts.RealDeployment();
        var realResults = real.Services.GetRequiredService<IStageResultsService>();
        Assert.Equal(ScanResultsSources.Unconfigured, realResults.Source);
        var page = await realResults.ListRecoverabilityAsync(ct: Ct);
        Assert.Empty(page.Items);
        Assert.Equal(StageResultsMessages.Unconfigured, page.Message);
        Assert.Same(real.Services.GetRequiredService<IStageResultsService>(), realResults);
        Assert.Same(real.Services.GetRequiredService<IStageModuleCatalogService>(), real.Services.GetRequiredService<IStageModuleCatalogService>());
    }

    [Fact]
    public async Task ATrapOnTheScoreInputSource_IsNeverResolved_ByTheServiceOrTheSamplesOrTheMapper()
    {
        var services = new ServiceCollection();
        services.AddSingleton<IScoreInputSource>(_ => throw new InvalidOperationException("the score input source must never be resolved"));
        services.AddSingleton<IScanResultsReader>(new FakeReader(ScanResultsSources.Demo) { Strict = true });
        services.AddSingleton(new ScanResultsOptions());
        services.AddSingleton<DemoStageSamples>();
        services.AddSingleton<TimeProvider>(new FakeTimeProvider(Noon));
        services.AddSingleton<IStageResultsService, StageResultsService>();
        await using var provider = services.BuildServiceProvider();

        var service = provider.GetRequiredService<IStageResultsService>();
        var rows = (await service.ListRecoverabilityAsync(ct: Ct)).Items;
        await service.GetRunEvidenceAsync(rows.First(row => row.Kind == RecoverabilityKinds.Cell).LastDrillId!, Ct);
        await service.GetProtectionPostureAsync(rows.First(row => row.Kind == RecoverabilityKinds.Cell).CellId!, Ct);

        Assert.NotEmpty(rows);
    }

    private sealed class FakeReader(string source) : IScanResultsReader
    {
        public List<RecordedStageDrill> Drills { get; } = [];

        public List<ScanResultsQuery> Queries { get; } = [];

        public Exception? Failure { get; set; }

        public bool Strict { get; set; }

        public int Calls { get; private set; }

        public string Source => source;

        public ScanResultsStatus GetStatus() => new(source, ScanResultsState.Ok);

        public Task<IReadOnlyList<RecordedDrill>> ListValidationsAsync(ScanResultsQuery query, CancellationToken ct = default) =>
            throw new InvalidOperationException("The recorded members are not what this read model reads.");

        public Task<RecordedDrill?> GetValidationAsync(string validationId, CancellationToken ct = default) =>
            throw new InvalidOperationException("The recorded members are not what this read model reads.");

        public Task<ScanResultsStatus> ProbeAsync(CancellationToken ct = default) => Task.FromResult(GetStatus());

        public Task<IReadOnlyList<RecordedStageDrill>> ListStageDrillsAsync(ScanResultsQuery query, CancellationToken ct = default)
        {
            Touch();
            Queries.Add(query);
            IReadOnlyList<RecordedStageDrill> found = [.. Drills
                .Where(drill => query.CellId is null || drill.Drill.CellId == query.CellId)
                .OrderByDescending(drill => drill.Drill.TimeGenerated)
                .Take(query.Limit)];
            return Task.FromResult(found);
        }

        public Task<RecordedStageDrill?> GetStageDrillAsync(string validationId, CancellationToken ct = default)
        {
            Touch();
            return Task.FromResult(Drills.FirstOrDefault(drill => drill.Drill.ValidationId == validationId));
        }

        private void Touch()
        {
            Calls++;
            if (Strict)
            {
                throw new InvalidOperationException("This source is never read.");
            }

            if (Failure is not null)
            {
                throw Failure;
            }
        }
    }
}
