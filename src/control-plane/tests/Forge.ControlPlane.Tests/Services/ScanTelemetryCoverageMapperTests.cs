using System.Collections.Immutable;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class ScanTelemetryCoverageMapperTests
{
    private static readonly DateTimeOffset RecordedAt = new(2026, 10, 22, 9, 30, 0, TimeSpan.Zero);

    [Fact]
    public void ToCoverage_WithoutModules_ReturnsNull()
    {
        Assert.Null(ScanTelemetryCoverageMapper.ToCoverage(Drill() with { ScanModules = null }));
        Assert.Null(ScanTelemetryCoverageMapper.ToCoverage(Drill() with { ScanModules = ImmutableArray<RecordedScanModule>.Empty }));
        Assert.Null(ScanTelemetryCoverageMapper.ToCoverage(Drill() with { ScanModules = default }));
    }

    [Fact]
    public void ToCoverage_MapsValidatedFieldsOrdersModulesAndKeepsTheFirstDuplicate()
    {
        var firstStorage = Module(
            "defender-storage-scan",
            ScanCoverageStates.Complete,
            fraction: 1,
            reason: "ignored-complete-reason",
            counts: new ScanFindingCounts(0, 1, 2, 0, 3));
        var drill = Drill() with
        {
            ScanModules = ImmutableArray.Create(
                Module("defender-ti", ScanCoverageStates.NotApplicable, fraction: 0, reason: "no-hash-source"),
                firstStorage,
                Module("defender-storage-scan", ScanCoverageStates.Partial, fraction: 0.5, reason: "later-duplicate")),
        };

        var coverage = ScanTelemetryCoverageMapper.ToCoverage(drill);

        Assert.NotNull(coverage);
        Assert.Equal(drill.ValidationId, coverage.OperationId);
        Assert.Equal(ScanCellTypes.ValidationTwin, coverage.CellType);
        Assert.Equal(drill.OverallResult, coverage.Overall);
        Assert.Equal(81, coverage.SecurityHealth);
        Assert.Equal(["defender-storage-scan", "defender-ti"], coverage.Modules.Select(module => module.Id));

        var storage = coverage.Modules[0];
        Assert.Equal(ScanCoverageStates.Complete, storage.State);
        Assert.Equal(1, storage.Fraction);
        Assert.Null(storage.Reason);
        Assert.Equal(new ScanFindingCounts(0, 1, 2, 0, 3), storage.FindingCounts);

        var threatIntel = coverage.Modules[1];
        Assert.Equal(ScanCoverageStates.NotApplicable, threatIntel.State);
        Assert.Equal("no-hash-source", threatIntel.Reason);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("private canary with spaces")]
    public void ToCoverage_UsesNotRecordedForAMissingOrInvalidReason(string? reason)
    {
        var drill = Drill() with
        {
            ScanModules = ImmutableArray.Create(Module("partner-scan", ScanCoverageStates.Unavailable, reason: reason)),
        };

        var coverage = ScanTelemetryCoverageMapper.ToCoverage(drill);

        Assert.Equal(ScanCoverageMapper.NotRecordedReason, Assert.Single(coverage!.Modules).Reason);
    }

    [Theory]
    [InlineData(CellType.ValidationTwin, ScanCellTypes.ValidationTwin)]
    [InlineData(CellType.RecoveryTwinEphemeral, ScanCellTypes.RecoveryTwinEphemeral)]
    [InlineData(CellType.RecoveryTwinPersistent, ScanCellTypes.RecoveryTwinPersistent)]
    [InlineData(CellType.Forensic, ScanCellTypes.Forensic)]
    [InlineData(CellType.Analytics, ScanCellTypes.Analytics)]
    public void ToCoverage_UsesTheRecordedCellTypeBeforeTheFallback(CellType recorded, string expected)
    {
        var drill = WithOneModule() with { CellType = recorded };

        var coverage = ScanTelemetryCoverageMapper.ToCoverage(drill, CellType.Analytics);

        Assert.Equal(expected, coverage!.CellType);
    }

    [Fact]
    public void ToCoverage_UsesTheKnownCellRecordWhenTheRowHasNoCellType()
    {
        var drill = WithOneModule() with { CellType = null };

        var coverage = ScanTelemetryCoverageMapper.ToCoverage(drill, CellType.RecoveryTwinPersistent);

        Assert.Equal(ScanCellTypes.RecoveryTwinPersistent, coverage!.CellType);
    }

    [Fact]
    public void ToCoverage_UsesUnknownAndNoRecommendationsWhenNeitherSourceKnowsTheCellType()
    {
        var defaults = Defaults("defender-ti");
        var drill = WithOneModule() with { CellType = null };

        var coverage = ScanTelemetryCoverageMapper.ToCoverage(drill, null, defaults);

        Assert.Equal("unknown", coverage!.CellType);
        Assert.Empty(coverage.RecommendedNotRun);
    }

    [Fact]
    public void ToCoverage_RecommendationIsEnabledDefaultsMinusPresentIdsInIdOrder()
    {
        var defaults = new Dictionary<string, ScanCellDefault>(StringComparer.Ordinal)
        {
            ["z-disabled"] = new(false, ScanModes.Gate, true),
            ["defender-ti"] = new(true, ScanModes.Advisory, false),
            ["backup-threat-verdict"] = new(true, ScanModes.Gate, true),
            ["defender-posture"] = new(true, ScanModes.Advisory, false),
            ["defender-storage-scan"] = new(true, ScanModes.Gate, true),
        };
        var drill = Drill() with
        {
            ScanModules = ImmutableArray.Create(
                Module("defender-storage-scan", ScanCoverageStates.Complete),
                Module("partner-scan", ScanCoverageStates.Unavailable, reason: "plugin-timeout")),
        };

        var coverage = ScanTelemetryCoverageMapper.ToCoverage(drill, defaults: defaults);

        Assert.Equal(
            ["backup-threat-verdict", "defender-posture", "defender-ti"],
            coverage!.RecommendedNotRun);
    }

    [Fact]
    public void ToCoverage_IsPureAndNeverReturnsStoredModuleTextAsAnExtraFinding()
    {
        var drill = Drill() with
        {
            ScanModules = ImmutableArray.Create(Module(
                "partner-scan",
                ScanCoverageStates.Unavailable,
                reason: "partner-timeout",
                counts: new ScanFindingCounts(0, 1, 0, 0, 0))),
        };

        var first = ScanTelemetryCoverageMapper.ToCoverage(drill);
        var second = ScanTelemetryCoverageMapper.ToCoverage(drill);

        Assert.Equal(JsonSerializer.Serialize(first), JsonSerializer.Serialize(second));
        Assert.DoesNotContain("title", JsonSerializer.Serialize(first), StringComparison.Ordinal);
        Assert.Equal("partner-scan", Assert.Single(first!.Modules).Id);
    }

    private static RecordedDrill WithOneModule() => Drill() with
    {
        ScanModules = ImmutableArray.Create(Module("defender-ti", ScanCoverageStates.Complete)),
    };

    private static RecordedDrill Drill() => new()
    {
        ValidationId = "val-20261022-001",
        CellId = "vtwin-dev-001",
        CustomerId = "cust-contoso",
        TimeGenerated = RecordedAt,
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
        SmokeTestsPassed = 2,
        CellType = CellType.ValidationTwin,
    };

    private static RecordedScanModule Module(
        string id,
        string state,
        double fraction = 1,
        string? reason = null,
        ScanFindingCounts? counts = null) => new()
        {
            Id = id,
            Mode = ScanModes.Gate,
            Required = true,
            State = state,
            Reason = reason,
            Fraction = fraction,
            FindingCounts = counts ?? new ScanFindingCounts(0, 0, 0, 0, 0),
        };

    private static Dictionary<string, ScanCellDefault> Defaults(string id) =>
        new(StringComparer.Ordinal)
        {
            [id] = new(true, ScanModes.Advisory, false),
        };
}
