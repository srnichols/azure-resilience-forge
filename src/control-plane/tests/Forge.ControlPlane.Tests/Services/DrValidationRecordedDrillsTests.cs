using System.Collections.Immutable;
using System.Text.Json;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Data;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class DrValidationRecordedDrillsTests
{
    private static readonly DateTimeOffset Now = new(2026, 10, 22, 10, 0, 0, TimeSpan.Zero);
    private static readonly DependencyUnavailableException Unavailable =
        new("Recorded drill results can't be read from the workspace (service-error).");

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task ListAllAsync_MergesInMemoryAndRecordedOperationsWithTheExistingFilterAndOrder()
    {
        var reader = new FakeReader
        {
            ListRows =
            [
                Drill("val-new", Now.AddMinutes(-1), "cell-1"),
                Drill("val-old", Now.AddMinutes(-10), "cell-1"),
            ],
        };
        var service = NewService(reader);
        service.SeedOperation(InMemory("op-memory", Now.AddMinutes(-5)));

        var all = (await service.ListAllAsync(ct: Ct)).ToList();
        var recorded = (await service.ListAllAsync("DR-VALIDATION-RECORDED", Ct)).ToList();

        Assert.Equal(["val-new", "op-memory", "val-old"], all.Select(operation => operation.Id));
        Assert.Equal(["val-new", "val-old"], recorded.Select(operation => operation.Id));
        Assert.Equal(new ScanResultsQuery(null, IDrValidationService.MaxHistoryLimit), reader.ListQueries[0]);
    }

    [Fact]
    public async Task GetHistoryAsync_UsesTheExistingCellFilterOrderingAndLimit()
    {
        var reader = new FakeReader
        {
            ListRows =
            [
                Drill("val-one", Now.AddMinutes(-1), "cell-1"),
                Drill("val-two", Now.AddMinutes(-2), "cell-2"),
                Drill("val-three", Now.AddMinutes(-4), "cell-1"),
            ],
        };
        var service = NewService(reader);
        service.SeedOperation(InMemory("op-memory", Now.AddMinutes(-3), "cell-1"));
        service.SeedOperation(InMemory("op-other", Now, "cell-2"));

        var history = (await service.GetHistoryAsync("cell-1", 2, Ct)).ToList();

        Assert.Equal(["val-one", "op-memory"], history.Select(operation => operation.Id));
        Assert.Equal(new ScanResultsQuery("cell-1", 2), reader.ListQueries[0]);
        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => service.GetHistoryAsync("cell-1", 0, Ct));
        await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => service.GetHistoryAsync("cell-1", 101, Ct));
        Assert.Single(reader.ListQueries);
    }

    [Fact]
    public async Task DetailReads_FallBackToTheReaderAndNeverPersistTheMappedOperation()
    {
        var drill = Drill("val-detail", Now, "cell-1");
        var reader = new FakeReader { Details = { [drill.ValidationId] = drill } };
        var service = NewService(reader);

        var first = await service.GetStatusAsync(drill.ValidationId, Ct);
        var second = await service.GetStatusAsync(drill.ValidationId, Ct);

        Assert.NotNull(first);
        Assert.NotNull(second);
        Assert.NotSame(first, second);
        Assert.Equal(JsonSerializer.Serialize(first), JsonSerializer.Serialize(second));
        Assert.Equal("dr-validation-recorded", first.OperationType);
        Assert.Equal(2, reader.DetailQueries.Count);

        reader.Details.Clear();
        Assert.Null(await service.GetStatusAsync(drill.ValidationId, Ct));
    }

    [Fact]
    public async Task InMemoryOperationsWinBeforeTheReaderAndRecordedOperationsRemainReadOnly()
    {
        var stored = InMemory("same-id", Now.AddMinutes(-2)) with { ErrorMessage = "in-memory" };
        var reader = new FakeReader
        {
            ListRows = [Drill(stored.Id, Now, "cell-reader")],
            Details = { [stored.Id] = Drill(stored.Id, Now, "cell-reader") },
        };
        var service = NewService(reader);
        service.SeedOperation(stored);

        var status = await service.GetStatusAsync(stored.Id, Ct);

        Assert.Same(stored, status);
        Assert.Empty(reader.DetailQueries);
        Assert.Equal(
            [stored.Id],
            (await service.ListAllAsync(ct: Ct)).Select(operation => operation.Id));
    }

    [Fact]
    public async Task ConfidenceAndCoverageReadTheMappedRecordedRowIncludingCellAndCatalogFallbacks()
    {
        var drill = Drill("val-fallback", Now, "cell-1") with
        {
            CellType = null,
            ScanModules = ImmutableArray.Create(Module("defender-storage-scan", ScanCoverageStates.Complete)),
        };
        var reader = new FakeReader { Details = { [drill.ValidationId] = drill } };
        var knownCell = Cell("cell-1", CellType.Forensic);
        var cells = Cells(knownCell);
        var catalog = Catalog(ScanCellTypes.Forensic, new Dictionary<string, ScanCellDefault>
        {
            ["defender-posture"] = new(true, ScanModes.Advisory, false),
            ["defender-storage-scan"] = new(true, ScanModes.Gate, true),
        });
        var service = NewService(reader, cells.Object, catalog.Object);

        var confidence = await service.GetConfidenceAsync(drill.ValidationId, Ct);
        var coverage = await service.GetScanCoverageAsync(drill.ValidationId, Ct);

        Assert.Equal(88, confidence!.ConfidenceScore);
        Assert.Equal(45, confidence.RtoAchievedMinutes);
        Assert.Equal(ScanCellTypes.Forensic, coverage!.CellType);
        Assert.Equal(["defender-posture"], coverage.RecommendedNotRun);
        cells.Verify(service => service.GetByIdAsync("cell-1", Ct), Times.Once());
        catalog.Verify(service => service.GetDefaults(ScanCellTypes.Forensic), Times.Once());
    }

    [Fact]
    public async Task Confidence_OfAnErrorOrUnmeasuredRecordedDrill_IsNull()
    {
        var error = Drill("val-error", Now, "cell-1") with { OverallResult = ScanOverallResults.Error };
        var unmeasured = Drill("val-unmeasured", Now, "cell-1") with { RPOActualSeconds = null };
        var reader = new FakeReader { Details = { [error.ValidationId] = error, [unmeasured.ValidationId] = unmeasured } };
        var service = NewService(reader);

        Assert.Null(await service.GetConfidenceAsync(error.ValidationId, Ct));
        Assert.Null(await service.GetConfidenceAsync(unmeasured.ValidationId, Ct));
    }

    [Fact]
    public async Task ScanCoverage_PreservesExistingNotFoundBusinessRuleAndNoCoverageRules()
    {
        var failed = Drill("val-error", Now, "cell-1") with { OverallResult = ScanOverallResults.Error };
        var withoutModules = Drill("val-no-coverage", Now, "cell-1") with { ScanModules = null };
        var successful = Drill("val-fail", Now, "cell-1") with { OverallResult = ScanOverallResults.Fail };
        var reader = new FakeReader
        {
            Details =
            {
                [failed.ValidationId] = failed,
                [withoutModules.ValidationId] = withoutModules,
                [successful.ValidationId] = successful,
            },
        };
        var service = NewService(reader);

        var missing = await Assert.ThrowsAsync<NotFoundException>(() => service.GetScanCoverageAsync("val-missing", Ct));
        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => service.GetScanCoverageAsync(failed.ValidationId, Ct));
        Assert.Null(await service.GetScanCoverageAsync(withoutModules.ValidationId, Ct));
        Assert.Equal(ScanOverallResults.Fail, (await service.GetScanCoverageAsync(successful.ValidationId, Ct))!.Overall);
        Assert.Equal("Operation 'val-missing' not found.", missing.Message);
        Assert.Contains("has no scan coverage", refusal.Message, StringComparison.Ordinal);
        Assert.Equal(OperationStatus.Failed, (await service.GetStatusAsync(failed.ValidationId, Ct))!.Status);
    }

    [Fact]
    public async Task InvalidIds_DoNotReachTheReaderAndKeepTheCurrentNullOrNotFoundAnswers()
    {
        var reader = new FakeReader();
        var service = NewService(reader);
        const string invalid = "not a valid id";

        Assert.Null(await service.GetStatusAsync(invalid, Ct));
        Assert.Null(await service.GetConfidenceAsync(invalid, Ct));
        await Assert.ThrowsAsync<NotFoundException>(() => service.GetScanCoverageAsync(invalid, Ct));

        Assert.Empty(reader.DetailQueries);
    }

    [Fact]
    public async Task AReaderFailure_PropagatesFromEveryReadInsteadOfReturningPartialOrEmptyData()
    {
        var reader = new FakeReader { Failure = Unavailable };
        var service = NewService(reader);
        service.SeedOperation(InMemory("op-memory", Now));

        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.ListAllAsync(ct: Ct)));
        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetHistoryAsync("cell-1", 1, Ct)));
        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetStatusAsync("val-read", Ct)));
        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetConfidenceAsync("val-read", Ct)));
        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetScanCoverageAsync("val-read", Ct)));
    }

    [Fact]
    public async Task CosmosHost_FallsBackToARecordedDrillAndStillPrefersTheDurableOperation()
    {
        var cosmos = new FakeCosmosContainer();
        var drill = Drill("val-cosmos", Now, "cell-1");
        var reader = new FakeReader { Details = { [drill.ValidationId] = drill } };
        var service = NewCosmosService(cosmos, reader);

        var fallback = await service.GetStatusAsync(drill.ValidationId, Ct);

        Assert.NotNull(fallback);
        Assert.Equal(RecordedDrillMapper.RecordedOperationType, fallback.OperationType);
        var stored = InMemory(drill.ValidationId, Now.AddMinutes(-10)) with { ErrorMessage = "cosmos-first" };
        await service.RecordAsync(stored, Ct);

        var preferred = await service.GetStatusAsync(drill.ValidationId, Ct);

        Assert.Equal(stored, preferred);
        Assert.Equal("cosmos-first", preferred!.ErrorMessage);
        Assert.Single(reader.DetailQueries);
    }

    [Fact]
    public async Task CosmosHost_MergesListsAndHistoryWithCosmosFirstPrecedenceAndExistingRules()
    {
        var cosmos = new FakeCosmosContainer();
        var reader = new FakeReader
        {
            ListRows =
            [
                Drill("same-id", Now, "cell-1"),
                Drill("val-new", Now.AddMinutes(-1), "cell-1"),
                Drill("val-other-cell", Now.AddMinutes(1), "cell-2"),
            ],
        };
        var service = NewCosmosService(cosmos, reader);
        await service.RecordAsync(InMemory("same-id", Now.AddMinutes(-10)), Ct);
        await service.RecordAsync(InMemory("op-memory", Now.AddMinutes(-2)), Ct);

        var all = (await service.ListAllAsync(ct: Ct)).ToList();
        var recorded = (await service.ListAllAsync("VALIDATION-RECORDED", Ct)).ToList();
        var history = (await service.GetHistoryAsync("cell-1", 2, Ct)).ToList();

        Assert.Equal(["val-other-cell", "val-new", "op-memory", "same-id"], all.Select(operation => operation.Id));
        Assert.Equal("dr-validation-smoke", all.Single(operation => operation.Id == "same-id").OperationType);
        Assert.Equal(["val-other-cell", "val-new"], recorded.Select(operation => operation.Id));
        Assert.Equal(["val-new", "op-memory"], history.Select(operation => operation.Id));
        Assert.Equal(new ScanResultsQuery("cell-1", 2), reader.ListQueries[^1]);
    }

    [Fact]
    public async Task CosmosHost_PropagatesAReaderFailureFromEveryReadWithoutPartialResults()
    {
        var reader = new FakeReader { Failure = Unavailable };
        var service = NewCosmosService(new FakeCosmosContainer(), reader);

        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.ListAllAsync(ct: Ct)));
        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetHistoryAsync("cell-1", 1, Ct)));
        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetStatusAsync("val-read", Ct)));
        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetConfidenceAsync("val-read", Ct)));
        Assert.Same(Unavailable, await Assert.ThrowsAsync<DependencyUnavailableException>(() => service.GetScanCoverageAsync("val-read", Ct)));
    }

    [Fact]
    public async Task CosmosHost_DoesNotQueryTheReaderForInvalidIds()
    {
        var reader = new FakeReader();
        var service = NewCosmosService(new FakeCosmosContainer(), reader);
        const string invalid = "not a valid id";

        Assert.Null(await service.GetStatusAsync(invalid, Ct));
        Assert.Null(await service.GetConfidenceAsync(invalid, Ct));
        await Assert.ThrowsAsync<NotFoundException>(() => service.GetScanCoverageAsync(invalid, Ct));
        Assert.Empty(await service.GetHistoryAsync(invalid, 1, Ct));

        Assert.Empty(reader.DetailQueries);
        Assert.Empty(reader.ListQueries);
    }

    [Fact]
    public async Task CosmosHost_KeepsUnmeasuredOperationAndCoverageTogetherWithoutLeakingCanaryText()
    {
        const string canary = "CANARY-private-row-text";
        var drill = Drill("val-unmeasured", Now, "cell-1") with
        {
            CellType = null,
            RPOActualSeconds = null,
            ScanModules = ImmutableArray.Create(Module(
                "defender-storage-scan",
                ScanCoverageStates.Unavailable,
                reason: canary)),
        };
        var reader = new FakeReader { Details = { [drill.ValidationId] = drill } };
        var cells = Cells(Cell("cell-1", CellType.Forensic));
        var catalog = Catalog(ScanCellTypes.Forensic, new Dictionary<string, ScanCellDefault>
        {
            ["defender-posture"] = new(true, ScanModes.Advisory, false),
            ["defender-storage-scan"] = new(true, ScanModes.Gate, true),
        });
        var service = NewCosmosService(new FakeCosmosContainer(), reader, cells.Object, catalog.Object);

        var operation = await service.GetStatusAsync(drill.ValidationId, Ct);
        var coverage = await service.GetScanCoverageAsync(drill.ValidationId, Ct);
        var serialized = JsonSerializer.Serialize(new { operation, coverage });

        Assert.NotNull(operation);
        Assert.Null(operation.ConfidenceResult);
        Assert.NotNull(operation.ScanCoverage);
        Assert.NotNull(coverage);
        Assert.Equal(["defender-posture"], coverage.RecommendedNotRun);
        Assert.DoesNotContain(canary, serialized, StringComparison.Ordinal);
        Assert.Equal(
            ScanCoverageMapper.NotRecordedReason,
            Assert.Single(coverage.Modules).Reason);
        cells.Verify(service => service.GetByIdAsync("cell-1", Ct), Times.Exactly(2));
        catalog.Verify(service => service.GetDefaults(ScanCellTypes.Forensic), Times.Exactly(2));
    }

    [Fact]
    public async Task DemoUnconfiguredAndAbsentReadersKeepRecordedDrillsOutOfTheExistingStore()
    {
        foreach (var reader in new IScanResultsReader?[] { null, new DemoScanResultsReader(), new UnconfiguredScanResultsReader() })
        {
            var service = NewService(reader);

            Assert.Empty(await service.ListAllAsync(ct: Ct));
            Assert.Empty(await service.GetHistoryAsync("cell-1", ct: Ct));
            Assert.Null(await service.GetStatusAsync("val-none", Ct));
            Assert.Null(await service.GetConfidenceAsync("val-none", Ct));
            await Assert.ThrowsAsync<NotFoundException>(() => service.GetScanCoverageAsync("val-none", Ct));
        }
    }

    [Fact]
    public async Task ActivatorUtilitiesResolvesOptionalReaderCatalogAndLoggerArgumentsAfterTheSimulationFlag()
    {
        var drill = Drill("val-activator", Now, "cell-1");
        var reader = new FakeReader { Details = { [drill.ValidationId] = drill } };
        var catalog = Catalog(ScanCellTypes.ValidationTwin, new Dictionary<string, ScanCellDefault>());
        var services = new ServiceCollection()
            .AddSingleton(Mock.Of<ICellService>())
            .AddSingleton(TimeProvider.System)
            .AddSingleton<IScanResultsReader>(reader)
            .AddSingleton(catalog.Object)
            .AddSingleton<ILogger<DrValidationService>>(NullLogger<DrValidationService>.Instance)
            .BuildServiceProvider();

        var service = ActivatorUtilities.CreateInstance<DrValidationService>(services, false);

        Assert.Equal(drill.ValidationId, (await service.GetStatusAsync(drill.ValidationId, Ct))!.Id);
    }

    [Fact]
    public async Task TriggerAsyncCanNeverProduceARecordedOperation()
    {
        var cells = new CellService(TimeProvider.System);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var reader = new FakeReader();
        var service = new DrValidationService(cells, TimeProvider.System, simulateDrills: true, scanResultsReader: reader);

        var operation = await service.TriggerAsync(cell.Id, DrTestProfiles.Smoke, Ct);

        Assert.NotEqual(RecordedDrillMapper.RecordedOperationType, operation.OperationType);
        Assert.StartsWith("dr-validation-", operation.OperationType, StringComparison.Ordinal);
        Assert.DoesNotContain((await service.ListAllAsync(ct: Ct)), candidate => candidate.OperationType == RecordedDrillMapper.RecordedOperationType);
    }

    private static DrValidationService NewService(
        IScanResultsReader? reader,
        ICellService? cells = null,
        IScanCatalogService? catalog = null) => new(
            cells ?? Mock.Of<ICellService>(),
            TimeProvider.System,
            scanResultsReader: reader,
            scanCatalogService: catalog,
            logger: null);

    private static CosmosDrValidationService NewCosmosService(
        FakeCosmosContainer cosmos,
        IScanResultsReader? reader,
        ICellService? cells = null,
        IScanCatalogService? catalog = null) => new(
            new CosmosRepository(_ => cosmos.Container.Object),
            reader,
            catalog,
            cells);

    private static Mock<ICellService> Cells(Cell knownCell)
    {
        var cells = new Mock<ICellService>();
        cells.Setup(service => service.GetByIdAsync(knownCell.Id, It.IsAny<CancellationToken>()))
            .ReturnsAsync(knownCell);
        return cells;
    }

    private static Mock<IScanCatalogService> Catalog(
        string cellType,
        IReadOnlyDictionary<string, ScanCellDefault> defaults)
    {
        var catalog = new Mock<IScanCatalogService>();
        catalog.Setup(service => service.GetDefaults(cellType)).Returns(defaults);
        return catalog;
    }

    private static RecordedDrill Drill(string id, DateTimeOffset at, string cellId) => new()
    {
        ValidationId = id,
        CellId = cellId,
        CustomerId = "cust-1",
        TimeGenerated = at,
        OverallResult = ScanOverallResults.Pass,
        RTOActualSeconds = 2700,
        RTOTargetSeconds = 3600,
        RPOActualSeconds = 600,
        RPOTargetSeconds = 900,
        RTOMet = true,
        RPOMet = true,
        ConfidenceScore = 88,
        DataHealthScore = 86,
        InfraHealthScore = 84,
        RecoveryHealthScore = 90,
        SecurityHealthScore = 81,
        SmokeTestsTotal = 3,
        SmokeTestsPassed = 3,
        CellType = CellType.ValidationTwin,
        ScanModules = ImmutableArray.Create(Module("defender-storage-scan", ScanCoverageStates.Complete)),
    };

    private static RecordedScanModule Module(
        string id,
        string state,
        string? reason = null) => new()
    {
        Id = id,
        Mode = ScanModes.Gate,
        Required = true,
        State = state,
        Reason = reason,
        Fraction = state == ScanCoverageStates.Complete ? 1 : 0,
        FindingCounts = new ScanFindingCounts(0, 0, 0, 0, 0),
    };

    private static Operation InMemory(string id, DateTimeOffset at, string cellId = "cell-1") => new()
    {
        Id = id,
        CellId = cellId,
        CustomerId = "cust-1",
        OperationType = "dr-validation-smoke",
        Status = OperationStatus.Succeeded,
        StartedAt = at,
        CompletedAt = at.AddMinutes(10),
    };

    private static Cell Cell(string id, CellType type) => new()
    {
        Id = id,
        CustomerId = "cust-1",
        Region = "eastus2",
        Type = type,
        Status = CellStatus.Active,
        Size = "standard",
    };

    private sealed class FakeReader : IScanResultsReader
    {
        public string Source => ScanResultsSources.Workspace;
        public ScanResultsStatus GetStatus() => new(Source, ScanResultsState.Ok);
        public IReadOnlyList<RecordedDrill> ListRows { get; init; } = [];
        public Dictionary<string, RecordedDrill> Details { get; } = new(StringComparer.Ordinal);
        public List<ScanResultsQuery> ListQueries { get; } = [];
        public List<string> DetailQueries { get; } = [];
        public DependencyUnavailableException? Failure { get; init; }

        public Task<IReadOnlyList<RecordedDrill>> ListValidationsAsync(ScanResultsQuery query, CancellationToken ct = default)
        {
            ListQueries.Add(query);
            ct.ThrowIfCancellationRequested();
            return Failure is not null
                ? Task.FromException<IReadOnlyList<RecordedDrill>>(Failure)
                : Task.FromResult(ListRows);
        }

        public Task<RecordedDrill?> GetValidationAsync(string validationId, CancellationToken ct = default)
        {
            DetailQueries.Add(validationId);
            ct.ThrowIfCancellationRequested();
            return Failure is not null
                ? Task.FromException<RecordedDrill?>(Failure)
                : Task.FromResult(Details.GetValueOrDefault(validationId));
        }

        public Task<ScanResultsStatus> ProbeAsync(CancellationToken ct = default) => Task.FromResult(GetStatus());
    }
}
