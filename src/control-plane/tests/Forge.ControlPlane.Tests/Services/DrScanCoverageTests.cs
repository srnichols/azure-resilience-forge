using System.Globalization;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// <see cref="IDrValidationService.GetScanCoverageAsync"/> and the demo drills that carry scan coverage: three scored drills of the default
/// scenario, whose coverage is the mapper's reading of an embedded sample shaped like the shared scan fixture, so the seeds and fixture cannot drift apart.
/// </summary>
public sealed class DrScanCoverageTests
{
    private static readonly DateTimeOffset Now = new(2026, 10, 26, 12, 0, 0, TimeSpan.Zero);

    // The keys the mapper reads; the embedded samples must carry each, and the real fixture must have each (except the reason, which
    // only an incomplete module has and the fixture's two modules are both complete).
    private static readonly string[] MapperReads =
    [
        "schemaVersion",
        "runId",
        "profile.cellType",
        "engines",
        "engines[].engine.id",
        "engines[].mode",
        "engines[].required",
        "engines[].coverage.state",
        "engines[].coverage.fraction",
        "engines[].findings",
        "engines[].findings[].severity",
        "coverage.recommended",
    ];

    private const string ReasonPath = "engines[].coverage.reason";

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static DrValidationService Seeded(DemoScenario? scenario = null)
    {
        var service = new DrValidationService(new CellService(TimeProvider.System), TimeProvider.System, simulateDrills: true);
        foreach (var operation in (scenario ?? DemoScenarios.Default(Now)).Operations)
        {
            service.SeedOperation(operation);
        }

        return service;
    }

    private static Operation Seed(string operationId) => DemoScenarios.Default(Now).Operations.Single(operation => operation.Id == operationId);

    private static string Json(DrScanCoverage? coverage) => JsonSerializer.Serialize(coverage);

    private static List<string> Rows(DrScanCoverage coverage) => coverage.Modules.Select(ScanArtifacts.Render).ToList();

    private static string CellTypeOf(CellType type) => type switch
    {
        CellType.ValidationTwin => ScanCellTypes.ValidationTwin,
        CellType.RecoveryTwinEphemeral => ScanCellTypes.RecoveryTwinEphemeral,
        CellType.RecoveryTwinPersistent => ScanCellTypes.RecoveryTwinPersistent,
        CellType.Forensic => ScanCellTypes.Forensic,
        CellType.Analytics => ScanCellTypes.Analytics,
        _ => throw new ArgumentOutOfRangeException(nameof(type), type, "A CELL type of the control plane has no scan CELL type."),
    };

    // ---------------------------------------------------------------------------------------------------------------------
    // The service
    // ---------------------------------------------------------------------------------------------------------------------

    [Theory]
    [InlineData("op-001")]
    [InlineData("op-003")]
    [InlineData("op-004")]
    public async Task GetScanCoverage_ForASeededDrill_ReturnsTheCoverageItCarries(string operationId)
    {
        var scenario = DemoScenarios.Default(Now);
        var service = Seeded(scenario);

        var coverage = await service.GetScanCoverageAsync(operationId, Ct);

        Assert.NotNull(coverage);
        Assert.Same(scenario.Operations.Single(operation => operation.Id == operationId).ScanCoverage, coverage);
        Assert.Equal(operationId, coverage.OperationId);
    }

    [Fact]
    public async Task GetScanCoverage_ForAnUnknownOperation_IsNotFound()
    {
        var service = Seeded();

        var missing = await Assert.ThrowsAsync<NotFoundException>(() => service.GetScanCoverageAsync("op-nope", Ct));

        Assert.Equal("Operation 'op-nope' not found.", missing.Message);
    }

    [Fact]
    public async Task GetScanCoverage_ForAnUnknownOperation_NamesAnIdThatIsBoundedAndPrintable()
    {
        var service = Seeded();
        var hostile = "op-\u0007\n" + new string('y', 200);

        var missing = await Assert.ThrowsAsync<NotFoundException>(() => service.GetScanCoverageAsync(hostile, Ct));

        Assert.Equal("Operation 'op-??" + new string('y', 59) + "...' not found.", missing.Message);
    }

    [Theory]
    [InlineData("op-005", "Failed")]
    [InlineData("op-007", "InProgress")]
    [InlineData("op-008", "Pending")]
    [InlineData("op-009", "Pending")]
    public async Task GetScanCoverage_BeforeTheOperationHasSucceeded_IsABusinessRuleRefusal(string operationId, string status)
    {
        var service = Seeded();

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => service.GetScanCoverageAsync(operationId, Ct));

        Assert.Equal($"Operation '{operationId}' has no scan coverage: coverage exists once the operation has succeeded, and its status is {status}.", refusal.Message);
    }

    [Fact]
    public async Task GetScanCoverage_BeforeTheOperationHasSucceeded_NamesAnIdThatIsBoundedAndPrintable()
    {
        var service = Seeded();
        var hostile = "op-\u0007\n" + new string('y', 200);
        service.SeedOperation(new Operation { Id = hostile, CellId = "cell-con-eus-01", CustomerId = "cust-contoso", OperationType = "dr-validation-full", Status = OperationStatus.Pending });

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => service.GetScanCoverageAsync(hostile, Ct));

        Assert.Equal(
            "Operation 'op-??" + new string('y', 59) + "...' has no scan coverage: coverage exists once the operation has succeeded, and its status is Pending.",
            refusal.Message);
    }

    [Fact]
    public async Task GetScanCoverage_ForADrillThatSucceededWithoutCoverage_IsNull()
    {
        var service = Seeded();
        var ransomware = Seeded(DemoScenarios.Ransomware(Now));

        Assert.Null(await service.GetScanCoverageAsync("op-002", Ct));
        Assert.Null(await service.GetScanCoverageAsync("op-006", Ct));
        Assert.Null(await service.GetScanCoverageAsync("op-010", Ct));
        Assert.Null(await ransomware.GetScanCoverageAsync("op-r05", Ct));
    }

    [Fact]
    public async Task GetScanCoverage_ForADrillTheControlPlaneSimulated_IsNull()
    {
        var cells = new CellService(TimeProvider.System);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var service = new DrValidationService(cells, TimeProvider.System, simulateDrills: true);
        var drill = await service.TriggerAsync(cell.Id, DrTestProfiles.Smoke, Ct);

        Assert.Equal(OperationStatus.Succeeded, drill.Status);
        Assert.Null(drill.ScanCoverage);
        Assert.Null(await service.GetScanCoverageAsync(drill.Id, Ct));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    public async Task GetScanCoverage_WithABlankId_IsAnArgumentError(string? operationId)
    {
        var service = Seeded();

        await Assert.ThrowsAnyAsync<ArgumentException>(() => service.GetScanCoverageAsync(operationId!, Ct));
    }

    [Fact]
    public async Task GetScanCoverage_ChangesNothing()
    {
        var service = Seeded();
        var before = (await service.ListAllAsync(ct: Ct)).ToList();

        await service.GetScanCoverageAsync("op-001", Ct);
        await service.GetScanCoverageAsync("op-002", Ct);
        await Assert.ThrowsAsync<NotFoundException>(() => service.GetScanCoverageAsync("op-nope", Ct));
        await Assert.ThrowsAsync<BusinessRuleException>(() => service.GetScanCoverageAsync("op-005", Ct));

        Assert.Equal(before.Select(operation => operation.Id), (await service.ListAllAsync(ct: Ct)).Select(operation => operation.Id));
        Assert.True(before.SequenceEqual(await service.ListAllAsync(ct: Ct), ReferenceEqualityComparer.Instance));
    }

    [Fact]
    public async Task TheScenarioSwitcher_SeedsTheCoverage_AndASwitchLeavesNoneBehind()
    {
        var cells = new CellService(TimeProvider.System);
        var operations = new DrValidationService(cells, TimeProvider.System, simulateDrills: true);
        var switcher = new ScenarioSwitcher(
            new CustomerService(cells, new PermissiveDirectoryValidator(), TimeProvider.System),
            cells,
            operations,
            new PluginService(TimeProvider.System),
            new ManifestService(new InMemoryManifestSigner(), new InMemoryManifestSealStore(TimeProvider.System), TimeProvider.System),
            new RecoveryService(cells, TimeProvider.System),
            NullLogger<ScenarioSwitcher>.Instance,
            TimeProvider.System);

        await switcher.ApplyAsync("default", Ct);
        var seeded = await operations.GetScanCoverageAsync("op-004", Ct);
        Assert.NotNull(seeded);
        Assert.Equal(ScanOverallResults.Fail, seeded.Overall);

        await switcher.ApplyAsync("greenfield", Ct);
        await Assert.ThrowsAsync<NotFoundException>(() => operations.GetScanCoverageAsync("op-004", Ct));
    }

    // ---------------------------------------------------------------------------------------------------------------------
    // The demo drills
    // ---------------------------------------------------------------------------------------------------------------------

    [Fact]
    public void ExactlyThreeDrills_OfTheDefaultScenario_CarryCoverage_AndNoOtherOperationOfAnyScenario()
    {
        var carrying = DemoScenarios.All(Now)
            .SelectMany(scenario => scenario.Operations.Where(operation => operation.ScanCoverage is not null).Select(operation => $"{scenario.Id}/{operation.Id}"))
            .Order(StringComparer.Ordinal)
            .ToList();

        Assert.Equal(["default/op-001", "default/op-003", "default/op-004"], carrying);
    }

    [Theory]
    [InlineData("op-001")]
    [InlineData("op-003")]
    [InlineData("op-004")]
    public void ASeededDrillWithCoverage_IsASucceededOperationWithAScore_SoTheDrReportsGridHasARowForIt(string operationId)
    {
        var operation = Seed(operationId);

        Assert.Equal(OperationStatus.Succeeded, operation.Status);
        Assert.NotNull(operation.ConfidenceResult);
        Assert.StartsWith("dr-validation-", operation.OperationType, StringComparison.Ordinal);
    }

    [Fact]
    public void TheFailedSmokeDrill_StaysADrillThatDidNotRun_WithNoCoverage()
    {
        var failed = Seed("op-005");

        Assert.Equal(OperationStatus.Failed, failed.Status);
        Assert.Null(failed.ScanCoverage);
    }

    [Theory]
    [InlineData("op-001")]
    [InlineData("op-003")]
    [InlineData("op-004")]
    public void TheSeededCoverage_IsWhatTheMapperReadsOfTheEmbeddedSample(string operationId)
    {
        var expected = ScanCoverageMapper.FromArtifacts(DemoScanSamples.Stage4(operationId), DemoScanSamples.Stage6(operationId), operationId);

        Assert.NotNull(expected);
        Assert.Equal(Json(expected), Json(Seed(operationId).ScanCoverage));
    }

    [Theory]
    [InlineData("op-001")]
    [InlineData("op-003")]
    [InlineData("op-004")]
    public void TheSeededCoverage_UsesTheCellTypeOfTheSeededCell(string operationId)
    {
        var scenario = DemoScenarios.Default(Now);
        var operation = scenario.Operations.Single(candidate => candidate.Id == operationId);
        var cell = scenario.Cells.Single(candidate => candidate.Id == operation.CellId);

        Assert.Equal(CellTypeOf(cell.Type), operation.ScanCoverage!.CellType);
    }

    [Fact]
    public void Op001_EveryModuleIsComplete_AndTheDrillPasses()
    {
        var coverage = Seed("op-001").ScanCoverage!;

        Assert.Equal("op-001", coverage.OperationId);
        Assert.Equal(ScanCellTypes.RecoveryTwinPersistent, coverage.CellType);
        Assert.Equal(ScanOverallResults.Pass, coverage.Overall);
        Assert.Equal(0.96, coverage.SecurityHealth);
        Assert.Equal(
            [
                "defender-posture|advisory|False|complete|1|-|0/0/0/1/1",
                "defender-storage-scan|gate|True|complete|1|-|0/0/0/0/0",
                "defender-ti|advisory|False|complete|1|-|0/0/0/0/0",
            ],
            Rows(coverage));
        Assert.Empty(coverage.RecommendedNotRun);
    }

    [Fact]
    public void Op003_IsPartial_WithAModuleAwaitingItsScan_AndADisabledRecommendedModule()
    {
        var coverage = Seed("op-003").ScanCoverage!;

        Assert.Equal("op-003", coverage.OperationId);
        Assert.Equal(ScanCellTypes.RecoveryTwinPersistent, coverage.CellType);
        Assert.Equal(ScanOverallResults.Partial, coverage.Overall);
        Assert.Equal(0.72, coverage.SecurityHealth);
        Assert.Equal(
            [
                "defender-agentless-vm|advisory|False|partial|0.5|awaiting-scan|0/0/1/0/0",
                "defender-posture|advisory|False|complete|1|-|0/0/1/2/0",
                "defender-storage-scan|gate|True|complete|1|-|0/0/0/0/0",
                "defender-ti|advisory|False|skipped|0|disabled|0/0/0/0/0",
            ],
            Rows(coverage));
        Assert.Empty(coverage.RecommendedNotRun);
    }

    [Fact]
    public void Op004_IsFailed_ByAGateModuleWithAHighFinding()
    {
        var coverage = Seed("op-004").ScanCoverage!;

        Assert.Equal("op-004", coverage.OperationId);
        Assert.Equal(ScanCellTypes.ValidationTwin, coverage.CellType);
        Assert.Equal(ScanOverallResults.Fail, coverage.Overall);
        Assert.Equal(0.41, coverage.SecurityHealth);
        Assert.Equal(
            [
                "defender-posture|advisory|False|complete|1|-|0/0/2/1/0",
                "defender-storage-scan|gate|False|complete|1|-|0/1/1/0/0",
                "defender-ti|advisory|False|complete|1|-|0/0/0/0/0",
            ],
            Rows(coverage));
        Assert.Empty(coverage.RecommendedNotRun);
        Assert.Contains(coverage.Modules, module => module.Mode == ScanModes.Gate && module.FindingCounts.High > 0);
    }

    [Fact]
    public void TheSeededCoverage_CarriesNoFindingTextOrReference_ThoughTheSamplesHaveThem()
    {
        foreach (var operationId in DemoScanSamples.OperationIds)
        {
            Assert.Contains("\"title\"", DemoScanSamples.Stage4(operationId), StringComparison.Ordinal);
            Assert.Contains("\"resourceRef\"", DemoScanSamples.Stage4(operationId), StringComparison.Ordinal);
            var json = Json(Seed(operationId).ScanCoverage);
            Assert.DoesNotContain("restored/", json, StringComparison.Ordinal);
            Assert.DoesNotContain("Example", json, StringComparison.Ordinal);
            Assert.DoesNotContain("evidence", json, StringComparison.OrdinalIgnoreCase);
        }
    }

    [Fact]
    public void TheEmbeddedSamples_AreTheThreeDrills_OfTheDefaultScenario()
    {
        Assert.Equal(["op-001", "op-003", "op-004"], DemoScanSamples.OperationIds.Order(StringComparer.Ordinal));
    }

    // ---------------------------------------------------------------------------------------------------------------------
    // The samples and the real fixture cannot drift
    // ---------------------------------------------------------------------------------------------------------------------

    [Fact]
    public void TheRealFixture_HasEveryKeyTheMapperReads_ExceptTheReasonOfAnIncompleteModule()
    {
        var fixture = Paths(ScanArtifacts.FixtureStage4());

        foreach (var path in MapperReads)
        {
            Assert.Contains(path, fixture);
        }

        Assert.DoesNotContain(ReasonPath, fixture);
    }

    [Theory]
    [InlineData("op-001")]
    [InlineData("op-003")]
    [InlineData("op-004")]
    public void AnEmbeddedSample_UsesNoKeyThatTheRealFixtureLacks_ExceptTheReasonOfAnIncompleteModule(string operationId)
    {
        var fixture = Paths(ScanArtifacts.FixtureStage4());
        var sample = Paths(DemoScanSamples.Stage4(operationId));

        var invented = sample.Except(fixture).Where(path => path != ReasonPath).ToList();

        Assert.Empty(invented);
    }

    [Theory]
    [InlineData("op-001")]
    [InlineData("op-003")]
    [InlineData("op-004")]
    public void AnEmbeddedSample_CarriesEveryKeyTheMapperReads(string operationId)
    {
        var sample = Paths(DemoScanSamples.Stage4(operationId));

        foreach (var path in MapperReads)
        {
            Assert.Contains(path, sample);
        }
    }

    [Fact]
    public void TheSampleOfAnIncompleteDrill_RecordsAReasonForEveryIncompleteModule()
    {
        Assert.Contains(ReasonPath, Paths(DemoScanSamples.Stage4("op-003")));
        Assert.DoesNotContain(ReasonPath, Paths(DemoScanSamples.Stage4("op-001")));
        Assert.DoesNotContain(ReasonPath, Paths(DemoScanSamples.Stage4("op-004")));
    }

    [Theory]
    [InlineData("op-001")]
    [InlineData("op-003")]
    [InlineData("op-004")]
    public void AnEmbeddedStage6Sample_CarriesTheVerdictAndTheSecurityHealthTheMapperReads(string operationId)
    {
        using var document = JsonDocument.Parse(DemoScanSamples.Stage6(operationId));

        Assert.Equal(JsonValueKind.String, document.RootElement.GetProperty("overallResult").ValueKind);
        Assert.Equal(JsonValueKind.Number, document.RootElement.GetProperty("securityHealth").ValueKind);
        Assert.Equal(JsonValueKind.Number, document.RootElement.GetProperty("overall").ValueKind);
        Assert.Equal(JsonValueKind.String, document.RootElement.GetProperty("runId").ValueKind);
    }

    [Fact]
    public void TheSamples_OfTheTwoStages_DescribeTheSameRun_OfEveryDrill()
    {
        foreach (var operationId in DemoScanSamples.OperationIds)
        {
            using var stage4 = JsonDocument.Parse(DemoScanSamples.Stage4(operationId));
            using var stage6 = JsonDocument.Parse(DemoScanSamples.Stage6(operationId));

            Assert.Equal(stage4.RootElement.GetProperty("runId").GetString(), stage6.RootElement.GetProperty("runId").GetString());
        }
    }

    [Fact]
    public void ThePathsOfTheRealFixture_AreTheOnesTheSamplesAreComparedWith()
    {
        // A guard on the helper: the fixture really has these, so a collector that finds nothing cannot make the comparisons pass.
        var fixture = Paths(ScanArtifacts.FixtureStage4());

        Assert.Contains("engines[].findings[].resourceRef", fixture);
        Assert.Contains("engines[].coverage.scope.unit", fixture);
        Assert.Contains("coverage.requiredIncomplete", fixture);
        Assert.True(fixture.Count > 40, $"Only {fixture.Count} paths were found in the fixture.");
    }

    private static SortedSet<string> Paths(string json)
    {
        using var document = JsonDocument.Parse(json);
        var paths = new SortedSet<string>(StringComparer.Ordinal);
        Collect(document.RootElement, string.Empty, paths);
        return paths;
    }

    // Every property is a path, and the properties of the objects in an array are paths of the array's element; the elements that
    // are plain values add nothing, so an empty array and an array of ids both stand as the array itself.
    private static void Collect(JsonElement element, string path, SortedSet<string> paths)
    {
        switch (element.ValueKind)
        {
            case JsonValueKind.Object:
                foreach (var property in element.EnumerateObject())
                {
                    var child = path.Length == 0 ? property.Name : path + "." + property.Name;
                    paths.Add(child);
                    Collect(property.Value, child, paths);
                }

                break;
            case JsonValueKind.Array:
                foreach (var item in element.EnumerateArray())
                {
                    if (item.ValueKind is JsonValueKind.Object or JsonValueKind.Array)
                    {
                        Collect(item, path + "[]", paths);
                    }
                }

                break;
            default:
                break;
        }
    }
}
